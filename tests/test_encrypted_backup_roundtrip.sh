#!/usr/bin/env bash
# tests/test_encrypted_backup_roundtrip.sh
# Unit & round-trip smoke tests for encrypted S3 backup/restore scripts and
# DBA diagnostics runner. Uses ephemeral keys strictly inside a temporary
# directory cleaned on EXIT; contains ZERO real secrets.

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BACKUP_SCRIPT="${ROOT_DIR}/scripts/backup/backup-s3-encrypted.sh"
RESTORE_SCRIPT="${ROOT_DIR}/scripts/backup/restore-s3-encrypted.sh"
DIAG_SCRIPT="${ROOT_DIR}/scripts/diagnostics/run-diagnostics.sh"

TMP_DIR="$(mktemp -d)"
chmod 700 "$TMP_DIR"
trap 'rm -rf "$TMP_DIR"' EXIT INT TERM

pass() { echo "[PASS] $*"; }
fail() { echo "[FAIL] $*" >&2; exit 1; }

sha256_file() {
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{print $1}'
    else
        shasum -a 256 "$1" | awk '{print $1}'
    fi
}

# 1. --help checks
bash "$BACKUP_SCRIPT" --help >/dev/null && pass "backup-s3-encrypted.sh --help"
bash "$RESTORE_SCRIPT" --help >/dev/null && pass "restore-s3-encrypted.sh --help"
bash "$DIAG_SCRIPT" --help >/dev/null && pass "run-diagnostics.sh --help"

# 2. Fail-closed checks
if AGE_PUBLIC_RECIPIENT="" bash "$BACKUP_SCRIPT" --local-only --dry-run >/dev/null 2>&1; then
    fail "Expected fail-closed exit when AGE_PUBLIC_RECIPIENT is empty"
else
    pass "backup-s3-encrypted.sh fails closed on missing AGE_PUBLIC_RECIPIENT"
fi

if AGE_PUBLIC_RECIPIENT="not-an-age-recipient" bash "$BACKUP_SCRIPT" --local-only --dry-run >/dev/null 2>&1; then
    fail "Expected fail-closed exit on invalid AGE_PUBLIC_RECIPIENT format"
else
    pass "backup-s3-encrypted.sh fails closed on invalid recipient format"
fi

if bash "$RESTORE_SCRIPT" --local-file /nonexistent/file.sql.gz.age --restore >/dev/null 2>&1; then
    fail "Expected fail-closed exit when --restore is called without --confirm-restore"
else
    pass "restore-s3-encrypted.sh fails closed on --restore without --confirm-restore"
fi

# 3. Asymmetric round-trip test with `age` (if installed)
if command -v age >/dev/null 2>&1 && command -v age-keygen >/dev/null 2>&1; then
    AGE_KEY_FILE="${TMP_DIR}/ephemeral-age.key"
    age-keygen -o "$AGE_KEY_FILE" >/dev/null 2>&1
    AGE_PUB="$(awk '/^# public key:/ {print $4}' "$AGE_KEY_FILE")"

    AGE_PUBLIC_RECIPIENT="$AGE_PUB" bash "$BACKUP_SCRIPT" --local-only --dry-run >/dev/null
    pass "backup-s3-encrypted.sh --dry-run accepted ephemeral age public recipient"

    ARCHIVE="${TMP_DIR}/pg_cluster_test.sql.gz.age"
    printf -- '-- test sql payload\nSELECT 1;\n' | gzip -6 | age -r "$AGE_PUB" -o "$ARCHIVE"
    printf '%s  %s\n' "$(sha256_file "$ARCHIVE")" "$(basename "$ARCHIVE")" > "${ARCHIVE}.sha256"

    # Verify round-trip via --identity-fd (key never passed via CLI arg)
    bash "$RESTORE_SCRIPT" --local-file "$ARCHIVE" --verify-only --identity-fd 3 3<"$AGE_KEY_FILE" >/dev/null
    pass "age asymmetric encrypt -> SHA-256 -> restore-s3-encrypted.sh --verify-only round-trip"

    # Tamper check (must fail closed BEFORE decryption)
    printf 'corrupted' >> "$ARCHIVE"
    if bash "$RESTORE_SCRIPT" --local-file "$ARCHIVE" --verify-only --identity-fd 3 3<"$AGE_KEY_FILE" >/dev/null 2>&1; then
        fail "Expected fail-closed SHA-256 rejection on tampered age archive"
    else
        pass "restore-s3-encrypted.sh rejected tampered age archive via SHA-256"
    fi
else
    echo "[SKIP] age/age-keygen not installed locally; skipping live age round-trip (tested in CI)"
fi

# 4. Asymmetric round-trip test with `openssl-cms` (if openssl installed)
if command -v openssl >/dev/null 2>&1; then
    CMS_PRIV="${TMP_DIR}/ephemeral-cms.key"
    CMS_CERT="${TMP_DIR}/ephemeral-cms.crt"
    openssl req -x509 -newkey rsa:2048 -nodes \
        -keyout "$CMS_PRIV" -out "$CMS_CERT" \
        -subj "/CN=pg-backup-ephemeral-test" -days 1 >/dev/null 2>&1

    BACKUP_CMS_CERT_FILE="$CMS_CERT" bash "$BACKUP_SCRIPT" --cipher openssl-cms --local-only --dry-run >/dev/null
    pass "backup-s3-encrypted.sh --cipher openssl-cms --dry-run passed"

    CMS_ARCHIVE="${TMP_DIR}/pg_cluster_test.sql.gz.cms"
    printf -- '-- test sql payload\nSELECT 42;\n' | gzip -6 \
        | openssl cms -encrypt -aes-256-cbc -binary -outform DER -out "$CMS_ARCHIVE" "$CMS_CERT"
    printf '%s  %s\n' "$(sha256_file "$CMS_ARCHIVE")" "$(basename "$CMS_ARCHIVE")" > "${CMS_ARCHIVE}.sha256"

    bash "$RESTORE_SCRIPT" --local-file "$CMS_ARCHIVE" --verify-only --identity-fd 3 3<"$CMS_PRIV" >/dev/null
    pass "openssl-cms asymmetric encrypt -> SHA-256 -> restore-s3-encrypted.sh --verify-only round-trip"

    # Tamper rejection
    printf 'tamper' >> "$CMS_ARCHIVE"
    if bash "$RESTORE_SCRIPT" --local-file "$CMS_ARCHIVE" --verify-only --identity-fd 3 3<"$CMS_PRIV" >/dev/null 2>&1; then
        fail "Expected fail-closed SHA-256 rejection on tampered openssl-cms archive"
    else
        pass "restore-s3-encrypted.sh rejected tampered openssl-cms archive via SHA-256"
    fi
fi

echo "✅ All encrypted backup & diagnostics smoke tests PASSED."
