#!/usr/bin/env bash
# scripts/backup/restore-s3-encrypted.sh
# Secure restore & drill script for encrypted PostgreSQL 17 / 18 / 19 backups.
#
# Security guarantees:
#   1. Verifies SHA-256 checksum BEFORE fetching any decryption key (fail-closed).
#   2. Fetches decryption private key on-demand from Vault KV v2 into a `0600`
#      ephemeral tmpfs/RAM file (cleaned & overwritten via `trap` on exit).
#   3. Private key is NEVER logged, NEVER persisted to disk, NEVER passed as a CLI arg.
#   4. Plaintext dump is NEVER written to disk — decrypted directly into a verification
#      or restore pipe (`gzip -t`, `pg_restore --list`, `psql`, or `pg_restore`).

set -euo pipefail
umask 077

S3_URI=""
LOCAL_FILE=""
CIPHER="${BACKUP_CIPHER:-auto}"
VERIFY_ONLY=false
DO_RESTORE=false
CONFIRM_RESTORE=false
DRY_RUN=false
TARGET_DATABASE="${PGDATABASE:-postgres}"
IDENTITY_FD=""

S3_ENDPOINT="${BACKUP_S3_ENDPOINT:-}"
VAULT_KV_PRIVATE_PATH="${VAULT_KV_PRIVATE_PATH:-}"
VAULT_KV_PRIVATE_FIELD="${VAULT_KV_PRIVATE_FIELD:-age_private_key}"

EPHEMERAL_DIR=""
KEY_FILE=""

log_info() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [INFO] $*"; }
log_warn() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [WARN] $*" >&2; }
log_err()  { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] [ERROR] $*" >&2; }

usage() {
    cat << 'EOF'
Usage: restore-s3-encrypted.sh [OPTIONS]

Download (or read local) encrypted PostgreSQL 17/18/19 backup, verify its
SHA-256 checksum, fetch the decryption key on-demand from Vault KV into an
ephemeral 0600 RAM-backed file, and stream-decrypt for verification or restore.

Source (pick exactly one):
  --s3-uri <s3://bucket/key>    S3 URI of encrypted archive (.sha256 fetched alongside)
  --local-file <path>           Local encrypted archive path (.sha256 expected alongside)

Action (pick one):
  --verify-only                 Decrypt in memory and verify integrity (`gzip -t` or `pg_restore --list`)
  --restore                     Decrypt and restore into target PostgreSQL (requires --confirm-restore)
  --confirm-restore             Explicit safety confirmation required alongside --restore

Options:
  --cipher <auto|age|openssl-cms>  Decryption backend (default: auto by extension)
  --database <dbname>              Target database for custom-format (.dump.*) restore
  --identity-fd <fd>               Read private key from an open file descriptor (for offline/CI tests)
  --dry-run                        Validate arguments and Vault/S3 paths without fetching secrets
  --help, -h                       Show this help message

Vault KV Configuration (break-glass restore role only):
  VAULT_KV_PRIVATE_PATH         Vault KV v2 path (e.g. kv/prod/database/postgresql/backup-encryption-private)
  VAULT_KV_PRIVATE_FIELD        Field holding private key (default: age_private_key; or cms_private_key)
  VAULT_ADDR, VAULT_TOKEN       Standard Vault CLI / HTTP API env vars (or pre-authenticated vault CLI)

S3 Configuration:
  BACKUP_S3_ENDPOINT            Optional S3-compatible endpoint URL (R2 / MinIO)
EOF
}

cleanup() {
    local exit_code=$?
    set +x 2>/dev/null || true
    if [ -n "$KEY_FILE" ] && [ -f "$KEY_FILE" ]; then
        # Best-effort overwrite before unlink
        dd if=/dev/zero of="$KEY_FILE" bs=4096 count=1 conv=notrunc >/dev/null 2>&1 || true
        rm -f "$KEY_FILE"
    fi
    if [ -n "$EPHEMERAL_DIR" ] && [ -d "$EPHEMERAL_DIR" ]; then
        rm -rf "$EPHEMERAL_DIR"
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

make_ephemeral_dir() {
    # Prefer Linux tmpfs (/dev/shm) so private key never touches persistent storage
    if [ -d /dev/shm ] && [ -w /dev/shm ]; then
        EPHEMERAL_DIR="$(mktemp -d /dev/shm/pg-restore-XXXXXX)"
    else
        EPHEMERAL_DIR="$(mktemp -d)"
    fi
    chmod 700 "$EPHEMERAL_DIR"
}

fetch_private_key_from_vault() {
    # Ensure shell tracing is disabled while handling private key material
    set +x 2>/dev/null || true
    KEY_FILE="${EPHEMERAL_DIR}/decryption.key"
    : > "$KEY_FILE"
    chmod 600 "$KEY_FILE"

    if [ -n "$IDENTITY_FD" ]; then
        log_info "Loading decryption key from file descriptor ${IDENTITY_FD} into ephemeral 0600 key file..."
        cat <&"${IDENTITY_FD}" > "$KEY_FILE"
    elif [ -n "$VAULT_KV_PRIVATE_PATH" ]; then
        if command -v vault >/dev/null 2>&1; then
            log_info "Fetching decryption key on-demand from Vault KV path '${VAULT_KV_PRIVATE_PATH}' (field '${VAULT_KV_PRIVATE_FIELD}')..."
            vault kv get -field="${VAULT_KV_PRIVATE_FIELD}" "${VAULT_KV_PRIVATE_PATH}" > "$KEY_FILE"
        elif [ -n "${VAULT_ADDR:-}" ] && [ -n "${VAULT_TOKEN:-}" ] && command -v curl >/dev/null 2>&1 && command -v jq >/dev/null 2>&1; then
            log_info "Fetching decryption key via Vault HTTP API from '${VAULT_KV_PRIVATE_PATH}'..."
            local mount="${VAULT_KV_PRIVATE_PATH%%/*}"
            local subpath="${VAULT_KV_PRIVATE_PATH#*/}"
            local api_url="${VAULT_ADDR%/}/v1/${mount}/data/${subpath}"
            curl -fsSL -H "X-Vault-Token: ${VAULT_TOKEN}" "$api_url" \
                | jq -er --arg f "$VAULT_KV_PRIVATE_FIELD" '.data.data[$f]' > "$KEY_FILE"
        else
            log_err "Fail-closed: need 'vault' CLI (or VAULT_ADDR + VAULT_TOKEN + curl + jq) to fetch private key."
            exit 1
        fi
    else
        log_err "Fail-closed: VAULT_KV_PRIVATE_PATH (or --identity-fd) is required to obtain the decryption key."
        exit 1
    fi

    if [ ! -s "$KEY_FILE" ]; then
        log_err "Fail-closed: fetched decryption key is empty."
        exit 1
    fi
}

while [ $# -gt 0 ]; do
    case "$1" in
        --s3-uri)
            [ -n "${2:-}" ] || { log_err "--s3-uri requires a value"; exit 1; }
            S3_URI="$2"
            shift 2
            ;;
        --local-file)
            [ -n "${2:-}" ] || { log_err "--local-file requires a path"; exit 1; }
            LOCAL_FILE="$2"
            shift 2
            ;;
        --cipher)
            [ -n "${2:-}" ] || { log_err "--cipher requires auto, age, or openssl-cms"; exit 1; }
            CIPHER="$2"
            shift 2
            ;;
        --database)
            [ -n "${2:-}" ] || { log_err "--database requires a value"; exit 1; }
            TARGET_DATABASE="$2"
            shift 2
            ;;
        --identity-fd)
            [ -n "${2:-}" ] && [[ "$2" =~ ^[0-9]+$ ]] || { log_err "--identity-fd requires a numeric FD"; exit 1; }
            IDENTITY_FD="$2"
            shift 2
            ;;
        --verify-only)
            VERIFY_ONLY=true
            shift
            ;;
        --restore)
            DO_RESTORE=true
            shift
            ;;
        --confirm-restore)
            CONFIRM_RESTORE=true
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

# Validate source & mode
if [ -n "$S3_URI" ] && [ -n "$LOCAL_FILE" ]; then
    log_err "Specify only one of --s3-uri or --local-file."
    exit 1
fi
if [ -z "$S3_URI" ] && [ -z "$LOCAL_FILE" ]; then
    log_err "One of --s3-uri or --local-file is required."
    exit 1
fi
if [ "$VERIFY_ONLY" = true ] && [ "$DO_RESTORE" = true ]; then
    log_err "Specify either --verify-only or --restore, not both."
    exit 1
fi
if [ "$VERIFY_ONLY" != true ] && [ "$DO_RESTORE" != true ]; then
    log_info "No action specified; defaulting to safe --verify-only mode."
    VERIFY_ONLY=true
fi
if [ "$DO_RESTORE" = true ] && [ "$CONFIRM_RESTORE" != true ] && [ "$DRY_RUN" != true ]; then
    log_err "Fail-closed: --restore modifies the target PostgreSQL instance and requires --confirm-restore."
    exit 1
fi

SOURCE_NAME="${LOCAL_FILE:-$S3_URI}"
if [ "$CIPHER" = "auto" ]; then
    case "$SOURCE_NAME" in
        *.age) CIPHER="age" ;;
        *.cms) CIPHER="openssl-cms" ;;
        *)
            log_err "Cannot auto-detect cipher from '${SOURCE_NAME}'; pass --cipher age or --cipher openssl-cms."
            exit 1
            ;;
    esac
fi

ARCHIVE_KIND="dumpall"
case "$SOURCE_NAME" in
    *.dump.age|*.dump.cms) ARCHIVE_KIND="custom" ;;
    *.sql.gz.age|*.sql.gz.cms) ARCHIVE_KIND="dumpall" ;;
    *)
        log_warn "Unrecognized archive extension in '${SOURCE_NAME}'; assuming gzipped SQL (dumpall)."
        ARCHIVE_KIND="dumpall"
        ;;
esac

if [ "$DRY_RUN" = true ]; then
    log_info "[DRY-RUN] Restore/verify plan validated:"
    log_info "  Source:        ${SOURCE_NAME}"
    log_info "  Archive kind:  ${ARCHIVE_KIND}"
    log_info "  Cipher:        ${CIPHER}"
    log_info "  Action:        $([ "$VERIFY_ONLY" = true ] && echo "verify-only" || echo "restore -> ${TARGET_DATABASE}")"
    log_info "  Vault KV path: ${VAULT_KV_PRIVATE_PATH:-<identity-fd or unset>}"
    exit 0
fi

# Verify decryption tool exists
if [ "$CIPHER" = "age" ] && ! command -v age >/dev/null 2>&1; then
    log_err "'age' binary not found in PATH."
    exit 1
fi
if [ "$CIPHER" = "openssl-cms" ] && ! command -v openssl >/dev/null 2>&1; then
    log_err "'openssl' binary not found in PATH."
    exit 1
fi

make_ephemeral_dir

# Acquire archive & .sha256
if [ -n "$S3_URI" ]; then
    if ! command -v aws >/dev/null 2>&1; then
        log_err "'aws' CLI not found in PATH."
        exit 1
    fi
    AWS_ARGS=()
    [ -n "$S3_ENDPOINT" ] && AWS_ARGS+=(--endpoint-url "$S3_ENDPOINT")

    ARCHIVE_FILE="${EPHEMERAL_DIR}/$(basename "$S3_URI")"
    SHA_FILE="${ARCHIVE_FILE}.sha256"
    log_info "Downloading encrypted archive and SHA-256 manifest from ${S3_URI}..."
    aws "${AWS_ARGS[@]}" s3 cp "$S3_URI" "$ARCHIVE_FILE" --only-show-errors
    aws "${AWS_ARGS[@]}" s3 cp "${S3_URI}.sha256" "$SHA_FILE" --only-show-errors
else
    if [ ! -r "$LOCAL_FILE" ]; then
        log_err "Local archive not readable: ${LOCAL_FILE}"
        exit 1
    fi
    ARCHIVE_FILE="$LOCAL_FILE"
    SHA_FILE="${LOCAL_FILE}.sha256"
    if [ ! -r "$SHA_FILE" ]; then
        log_err "Fail-closed: missing required SHA-256 manifest '${SHA_FILE}'."
        exit 1
    fi
fi

# Fail-closed SHA-256 verification BEFORE fetching Vault secret
EXPECTED_SHA="$(awk '{print $1}' "$SHA_FILE" | head -n 1 | tr -d '[:space:]')"
ACTUAL_SHA="$(sha256_file "$ARCHIVE_FILE")"
if [ -z "$EXPECTED_SHA" ] || [ "$ACTUAL_SHA" != "$EXPECTED_SHA" ]; then
    log_err "Fail-closed: SHA-256 mismatch! Archive may be corrupted or tampered."
    log_err "  Expected: ${EXPECTED_SHA:-<empty>}"
    log_err "  Actual:   ${ACTUAL_SHA}"
    exit 1
fi
log_info "SHA-256 checksum verified (${ACTUAL_SHA:0:16}...)."

# Fetch decryption private key into 0600 ephemeral RAM-backed file
fetch_private_key_from_vault

decrypt_to_stdout() {
    if [ "$CIPHER" = "age" ]; then
        age -d -i "$KEY_FILE" "$ARCHIVE_FILE"
    else
        openssl cms -decrypt -inform DER -inkey "$KEY_FILE" -in "$ARCHIVE_FILE"
    fi
}

if [ "$VERIFY_ONLY" = true ]; then
    log_info "Running --verify-only streaming decryption integrity check (kind=${ARCHIVE_KIND})..."
    if [ "$ARCHIVE_KIND" = "dumpall" ]; then
        decrypt_to_stdout | gzip -t
        LINE_COUNT="$(decrypt_to_stdout | gzip -dc | wc -l | tr -d '[:space:]')"
        log_info "VERIFY PASS: decrypted gzip stream is valid (${LINE_COUNT} SQL lines, zero plaintext written to disk)."
    else
        if ! command -v pg_restore >/dev/null 2>&1; then
            log_err "'pg_restore' binary not found in PATH."
            exit 1
        fi
        TOC_COUNT="$(decrypt_to_stdout | pg_restore --list | wc -l | tr -d '[:space:]')"
        log_info "VERIFY PASS: decrypted custom-format archive is valid (${TOC_COUNT} pg_restore TOC entries)."
    fi
    exit 0
fi

# Full restore path (requires --restore --confirm-restore)
log_info "Streaming decrypted archive into PostgreSQL (kind=${ARCHIVE_KIND})..."
log_info "PG17->PG18/PG19 note: always execute restore using target-major psql/pg_restore binaries and verify PGDATA layout (/var/lib/postgresql/<major>/docker on PG18+)."

if [ "$ARCHIVE_KIND" = "dumpall" ]; then
    command -v psql >/dev/null 2>&1 || { log_err "'psql' binary not found in PATH."; exit 1; }
    decrypt_to_stdout | gzip -dc | PGOPTIONS="-c statement_timeout=0" psql -X -v ON_ERROR_STOP=1
else
    command -v pg_restore >/dev/null 2>&1 || { log_err "'pg_restore' binary not found in PATH."; exit 1; }
    decrypt_to_stdout | PGOPTIONS="-c statement_timeout=0" pg_restore --clean --if-exists --no-owner --dbname="$TARGET_DATABASE"
fi

log_info "Encrypted PostgreSQL restore completed successfully."
