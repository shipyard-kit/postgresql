#!/usr/bin/env bash
# scripts/backup/backup-s3-encrypted.sh
# Encrypted PostgreSQL backup (PG 17 / 18 / 19) using asymmetric public-key encryption
# and S3 / S3-compatible (AWS S3, Cloudflare R2, MinIO) upload with size verification.
#
# Separation of Duties:
#   - This script ONLY uses the PUBLIC encryption recipient (`age` recipient or X.509 cert).
#   - It NEVER accesses, requests, or holds the decryption private key.
#   - Unencrypted SQL dumps NEVER touch disk (streamed directly into the encryptor).

set -euo pipefail
umask 077

MODE="dumpall"
CIPHER="${BACKUP_CIPHER:-age}"
DATABASE="${PGDATABASE:-postgres}"
OUTPUT_DIR="${BACKUP_OUTPUT_DIR:-}"
LOCAL_ONLY=false
DRY_RUN=false
KEEP_LOCAL=false

S3_BUCKET="${BACKUP_S3_BUCKET:-}"
S3_PREFIX="${BACKUP_S3_PREFIX:-postgresql/backups}"
S3_ENDPOINT="${BACKUP_S3_ENDPOINT:-}"
S3_SSE_MODE="${S3_SSE_MODE:-AES256}"

AGE_PUBLIC_RECIPIENT="${AGE_PUBLIC_RECIPIENT:-}"
AGE_PUBLIC_RECIPIENT_FILE="${AGE_PUBLIC_RECIPIENT_FILE:-}"
VAULT_KV_PUBLIC_PATH="${VAULT_KV_PUBLIC_PATH:-}"
VAULT_KV_PUBLIC_FIELD="${VAULT_KV_PUBLIC_FIELD:-age_public_recipient}"
BACKUP_CMS_CERT_FILE="${BACKUP_CMS_CERT_FILE:-}"

WORK_DIR=""

log_info() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [INFO] $*"; }
log_warn() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [WARN] $*" >&2; }
log_err()  { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [ERROR] $*" >&2; }

usage() {
    cat << 'EOF'
Usage: backup-s3-encrypted.sh [OPTIONS]

Stream-encrypt a PostgreSQL 17 / 18 / 19 backup using ONLY a public encryption
key (asymmetric `age` default, or `openssl-cms` fallback) and upload archive +
SHA-256 checksum manifest + metadata to S3 / S3-compatible storage.

Options:
  --mode <dumpall|custom>       Backup format:
                                  dumpall = pg_dumpall | gzip | encrypt (default)
                                  custom  = pg_dump -Fc | encrypt (single DB)
  --database <dbname>           Database name for --mode custom (default: $PGDATABASE or postgres)
  --cipher <age|openssl-cms>    Asymmetric encryption backend (default: age)
  --output-dir <dir>            Write archive into this directory (implies --keep-local)
  --local-only                  Skip S3 upload (for local testing or air-gapped staging)
  --keep-local                  Retain local encrypted archive after S3 upload
  --dry-run                     Validate configuration and print planned actions without executing
  --help, -h                    Show this help message

Public Recipient Configuration (encrypt-only; NEVER pass private keys here):
  AGE_PUBLIC_RECIPIENT          age1... public recipient string (for --cipher age)
  AGE_PUBLIC_RECIPIENT_FILE     Path to file containing age1... public recipient
  VAULT_KV_PUBLIC_PATH          Optional Vault KV v2 path (e.g. kv/prod/database/postgresql/backup-encryption-public)
  VAULT_KV_PUBLIC_FIELD         Vault field name (default: age_public_recipient)
  BACKUP_CMS_CERT_FILE          Public X.509 PEM certificate path (for --cipher openssl-cms)

S3 Configuration (required unless --local-only):
  BACKUP_S3_BUCKET              Target S3 bucket name
  BACKUP_S3_PREFIX              Key prefix inside bucket (default: postgresql/backups)
  BACKUP_S3_ENDPOINT            Optional S3-compatible endpoint URL (R2 / MinIO)
  S3_SSE_MODE                   Server-side encryption: AES256 (default), aws:kms, or none

PostgreSQL Connection (standard libpq env vars; SCRAM-SHA-256 compatible):
  PGHOST, PGPORT, PGUSER, PGDATABASE, PGSSLMODE, PGPASSFILE / PGPASSWORD
EOF
}

cleanup() {
    local exit_code=$?
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf "$WORK_DIR"
    fi
    exit "$exit_code"
}
trap cleanup EXIT INT TERM

sha256_file() {
    local target="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$target" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$target" | awk '{print $1}'
    else
        log_err "Neither sha256sum nor shasum is installed"
        exit 1
    fi
}

file_size_bytes() {
    local target="$1"
    wc -c < "$target" | tr -d '[:space:]'
}

resolve_age_recipient() {
    if [ -n "$AGE_PUBLIC_RECIPIENT" ]; then
        return 0
    fi
    if [ -n "$AGE_PUBLIC_RECIPIENT_FILE" ] && [ -r "$AGE_PUBLIC_RECIPIENT_FILE" ]; then
        AGE_PUBLIC_RECIPIENT="$(tr -d '[:space:]' < "$AGE_PUBLIC_RECIPIENT_FILE")"
        return 0
    fi
    if [ -n "$VAULT_KV_PUBLIC_PATH" ]; then
        if ! command -v vault >/dev/null 2>&1; then
            log_err "VAULT_KV_PUBLIC_PATH is set but 'vault' CLI is not installed"
            exit 1
        fi
        log_info "Fetching public encryption recipient from Vault KV path '${VAULT_KV_PUBLIC_PATH}' (field '${VAULT_KV_PUBLIC_FIELD}')..."
        AGE_PUBLIC_RECIPIENT="$(vault kv get -field="${VAULT_KV_PUBLIC_FIELD}" "${VAULT_KV_PUBLIC_PATH}" | tr -d '[:space:]')"
        return 0
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --mode)
            [ -n "${2:-}" ] || { log_err "--mode requires dumpall or custom"; exit 1; }
            MODE="$2"
            shift 2
            ;;
        --database)
            [ -n "${2:-}" ] || { log_err "--database requires a value"; exit 1; }
            DATABASE="$2"
            shift 2
            ;;
        --cipher)
            [ -n "${2:-}" ] || { log_err "--cipher requires age or openssl-cms"; exit 1; }
            CIPHER="$2"
            shift 2
            ;;
        --output-dir)
            [ -n "${2:-}" ] || { log_err "--output-dir requires a directory"; exit 1; }
            OUTPUT_DIR="$2"
            KEEP_LOCAL=true
            shift 2
            ;;
        --local-only)
            LOCAL_ONLY=true
            KEEP_LOCAL=true
            shift
            ;;
        --keep-local)
            KEEP_LOCAL=true
            shift
            ;;
        --dry-run)
            DRY_RUN=true
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            log_err "Unknown argument: $1"
            usage >&2
            exit 1
            ;;
    esac
done

case "$MODE" in
    dumpall|custom) ;;
    *)
        log_err "Invalid --mode '${MODE}'. Expected 'dumpall' or 'custom'."
        exit 1
        ;;
esac

case "$CIPHER" in
    age|openssl-cms) ;;
    *)
        log_err "Invalid --cipher '${CIPHER}'. Expected 'age' or 'openssl-cms'."
        exit 1
        ;;
esac

# Validate encryption tooling & public recipient (fail-closed)
if [ "$CIPHER" = "age" ]; then
    if ! command -v age >/dev/null 2>&1; then
        if [ "$DRY_RUN" = true ]; then
            log_warn "'age' binary not found in PATH (install Debian 'age' package or use --cipher openssl-cms)"
        else
            log_err "'age' binary not found in PATH. Install 'age' (pre-installed in ghcr.io/shipyard-kit/postgresql) or use --cipher openssl-cms."
            exit 1
        fi
    fi
    resolve_age_recipient
    if [ -z "$AGE_PUBLIC_RECIPIENT" ]; then
        log_err "Fail-closed: AGE_PUBLIC_RECIPIENT (or AGE_PUBLIC_RECIPIENT_FILE / VAULT_KV_PUBLIC_PATH) is required for --cipher age."
        exit 1
    fi
    if [[ ! "$AGE_PUBLIC_RECIPIENT" =~ ^age1[0-9a-z]{58}$ ]]; then
        log_err "Fail-closed: AGE_PUBLIC_RECIPIENT does not match expected age1 public recipient format (never pass a private key here)."
        exit 1
    fi
    RECIPIENT_FINGERPRINT="${AGE_PUBLIC_RECIPIENT:0:12}...${AGE_PUBLIC_RECIPIENT: -6}"
else
    if ! command -v openssl >/dev/null 2>&1; then
        log_err "'openssl' binary not found in PATH."
        exit 1
    fi
    if [ -z "$BACKUP_CMS_CERT_FILE" ] || [ ! -r "$BACKUP_CMS_CERT_FILE" ]; then
        log_err "Fail-closed: BACKUP_CMS_CERT_FILE must point to a readable public X.509 PEM certificate for --cipher openssl-cms."
        exit 1
    fi
    RECIPIENT_FINGERPRINT="$(openssl x509 -in "$BACKUP_CMS_CERT_FILE" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2 | cut -c1-23 || echo "x509-cert")"
fi

if [ "$LOCAL_ONLY" != true ]; then
    if [ -z "$S3_BUCKET" ]; then
        log_err "Fail-closed: BACKUP_S3_BUCKET is required unless --local-only is specified."
        exit 1
    fi
    if [ "$DRY_RUN" != true ] && ! command -v aws >/dev/null 2>&1; then
        log_err "'aws' CLI not found in PATH for S3 upload."
        exit 1
    fi
fi

# Check PostgreSQL client binaries
if [ "$MODE" = "dumpall" ]; then
    DUMP_BIN="pg_dumpall"
    EXT_BASE="sql.gz"
else
    DUMP_BIN="pg_dump"
    EXT_BASE="dump"
fi
CIPHER_EXT="age"
[ "$CIPHER" = "openssl-cms" ] && CIPHER_EXT="cms"

if [ "$DRY_RUN" != true ] && ! command -v "$DUMP_BIN" >/dev/null 2>&1; then
    log_err "Required PostgreSQL client binary '${DUMP_BIN}' not found in PATH."
    exit 1
fi

TIMESTAMP="$(date -u +%Y%m%dT%H%M%SZ)"
SAFE_DB_TAG="$(printf '%s' "$DATABASE" | tr -c 'A-Za-z0-9_.-' '_')"
if [ "$MODE" = "dumpall" ]; then
    ARCHIVE_BASENAME="pg_cluster_${TIMESTAMP}.${EXT_BASE}.${CIPHER_EXT}"
else
    ARCHIVE_BASENAME="pg_${SAFE_DB_TAG}_${TIMESTAMP}.${EXT_BASE}.${CIPHER_EXT}"
fi
S3_PREFIX_CLEAN="${S3_PREFIX#/}"
S3_PREFIX_CLEAN="${S3_PREFIX_CLEAN%/}"

if [ "$DRY_RUN" = true ]; then
    log_info "[DRY-RUN] Backup plan validated successfully:"
    log_info "  Mode:                 ${MODE} (${DUMP_BIN}, PGOPTIONS='-c statement_timeout=0')"
    log_info "  Cipher:               ${CIPHER} (public recipient: ${RECIPIENT_FINGERPRINT})"
    log_info "  Archive name:         ${ARCHIVE_BASENAME}"
    if [ "$LOCAL_ONLY" = true ]; then
        log_info "  Destination:          local-only (${OUTPUT_DIR:-<ephemeral>})"
    else
        log_info "  Destination:          s3://${S3_BUCKET}/${S3_PREFIX_CLEAN}/${ARCHIVE_BASENAME}"
        log_info "  S3 Endpoint:          ${S3_ENDPOINT:-<default AWS>}"
        log_info "  S3 SSE:               ${S3_SSE_MODE}"
    fi
    exit 0
fi

# Prepare output directory
if [ -n "$OUTPUT_DIR" ]; then
    mkdir -p "$OUTPUT_DIR"
    chmod 700 "$OUTPUT_DIR"
    DEST_DIR="$OUTPUT_DIR"
else
    WORK_DIR="$(mktemp -d)"
    chmod 700 "$WORK_DIR"
    DEST_DIR="$WORK_DIR"
fi

ARCHIVE_PATH="${DEST_DIR}/${ARCHIVE_BASENAME}"
SHA_PATH="${ARCHIVE_PATH}.sha256"
META_PATH="${ARCHIVE_PATH}.meta.json"

# Inspect client & server versions (PG17 / PG18 / PG19 cross-major safety check)
CLIENT_VER="$("$DUMP_BIN" --version 2>/dev/null | head -n 1 || echo "unknown")"
SERVER_VER="unknown"
SERVER_MAJOR=""
if command -v psql >/dev/null 2>&1; then
    SERVER_VER="$(PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=5000" \
        psql -X -t -A -c "SHOW server_version;" 2>/dev/null || echo "unknown")"
    SERVER_MAJOR="${SERVER_VER%%.*}"
    CLIENT_MAJOR="$(printf '%s' "$CLIENT_VER" | sed -n 's/.* \([0-9][0-9]*\)\..*/\1/p')"
    if [ -n "$SERVER_MAJOR" ] && [ -n "$CLIENT_MAJOR" ] && [ "$CLIENT_MAJOR" -lt "$SERVER_MAJOR" ] 2>/dev/null; then
        log_warn "Client ${DUMP_BIN} major (${CLIENT_MAJOR}) is older than server major (${SERVER_MAJOR}); use matching PG${SERVER_MAJOR} client tools!"
    fi
fi

log_info "Starting streaming encrypted backup (mode=${MODE}, cipher=${CIPHER}, server=${SERVER_VER}, recipient=${RECIPIENT_FINGERPRINT})..."

encrypt_stream() {
    if [ "$CIPHER" = "age" ]; then
        age -r "$AGE_PUBLIC_RECIPIENT" -o "$ARCHIVE_PATH"
    else
        openssl cms -encrypt -aes-256-cbc -binary -outform DER -out "$ARCHIVE_PATH" "$BACKUP_CMS_CERT_FILE"
    fi
}

# Stream directly from pg_dumpall/pg_dump into encryptor (no plaintext on disk)
if [ "$MODE" = "dumpall" ]; then
    PGOPTIONS="-c statement_timeout=0" pg_dumpall --clean --if-exists | gzip -6 | encrypt_stream
else
    PGOPTIONS="-c statement_timeout=0" pg_dump -Fc --no-owner --dbname="$DATABASE" | encrypt_stream
fi

ARCHIVE_BYTES="$(file_size_bytes "$ARCHIVE_PATH")"
if [ "$ARCHIVE_BYTES" -le 0 ]; then
    log_err "Encrypted archive is empty (${ARCHIVE_BYTES} bytes); aborting."
    exit 1
fi

ARCHIVE_SHA256="$(sha256_file "$ARCHIVE_PATH")"
printf '%s  %s\n' "$ARCHIVE_SHA256" "$ARCHIVE_BASENAME" > "$SHA_PATH"

cat << EOF > "$META_PATH"
{
  "timestamp_utc": "${TIMESTAMP}",
  "mode": "${MODE}",
  "database": "${DATABASE}",
  "archive": "${ARCHIVE_BASENAME}",
  "size_bytes": ${ARCHIVE_BYTES},
  "sha256": "${ARCHIVE_SHA256}",
  "cipher": "${CIPHER}",
  "public_recipient_fingerprint": "${RECIPIENT_FINGERPRINT}",
  "pg_server_version": "${SERVER_VER}",
  "pg_client_version": "${CLIENT_VER}"
}
EOF

log_info "Encrypted archive created: ${ARCHIVE_PATH} (${ARCHIVE_BYTES} bytes, sha256=${ARCHIVE_SHA256:0:16}...)"

if [ "$LOCAL_ONLY" != true ]; then
    AWS_ARGS=()
    if [ -n "$S3_ENDPOINT" ]; then
        AWS_ARGS+=(--endpoint-url "$S3_ENDPOINT")
    fi
    SSE_ARGS=()
    if [ "$S3_SSE_MODE" != "none" ] && [ -n "$S3_SSE_MODE" ]; then
        SSE_ARGS+=(--sse "$S3_SSE_MODE")
    fi

    S3_BASE_KEY="${S3_PREFIX_CLEAN}/${ARCHIVE_BASENAME}"
    S3_BASE_URI="s3://${S3_BUCKET}/${S3_BASE_KEY}"

    log_info "Uploading encrypted archive, SHA-256 manifest, and metadata to ${S3_BASE_URI}..."
    aws "${AWS_ARGS[@]}" s3 cp "$ARCHIVE_PATH" "${S3_BASE_URI}" "${SSE_ARGS[@]}" --only-show-errors
    aws "${AWS_ARGS[@]}" s3 cp "$SHA_PATH" "${S3_BASE_URI}.sha256" "${SSE_ARGS[@]}" --only-show-errors
    aws "${AWS_ARGS[@]}" s3 cp "$META_PATH" "${S3_BASE_URI}.meta.json" "${SSE_ARGS[@]}" --only-show-errors

    # Fail-closed remote object size verification
    REMOTE_BYTES="$(aws "${AWS_ARGS[@]}" s3api head-object \
        --bucket "$S3_BUCKET" \
        --key "$S3_BASE_KEY" \
        --query 'ContentLength' \
        --output text)"
    if [ "$REMOTE_BYTES" != "$ARCHIVE_BYTES" ]; then
        log_err "Fail-closed: S3 uploaded size mismatch (local=${ARCHIVE_BYTES}, remote=${REMOTE_BYTES})"
        exit 1
    fi
    log_info "Verified remote S3 object size: ${REMOTE_BYTES} bytes == local ${ARCHIVE_BYTES} bytes."
fi

if [ "$KEEP_LOCAL" != true ] && [ -z "$WORK_DIR" ]; then
    rm -f "$ARCHIVE_PATH" "$SHA_PATH" "$META_PATH"
fi

log_info "Encrypted PostgreSQL backup completed successfully."
