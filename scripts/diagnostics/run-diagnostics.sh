#!/usr/bin/env bash
# scripts/diagnostics/run-diagnostics.sh
# Safe, read-only PostgreSQL 17/18/19 health & slow-query diagnostic runner.
# Enforces `default_transaction_read_only=on` and `statement_timeout=15000`
# on every report run, and never prints credentials or DSNs.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPORT_SQL="${SCRIPT_DIR}/pg_health_report.sql"
VIEWS_SQL="${SCRIPT_DIR}/00-install-diagnostic-views.sql"

MODE="report"
STATEMENT_TIMEOUT_MS="${STATEMENT_TIMEOUT_MS:-15000}"
PSQL_EXTRA_ARGS=()

usage() {
    cat << 'EOF'
Usage: run-diagnostics.sh [OPTIONS] [-- <extra psql args>]

Strictly read-only PostgreSQL 17 / 18 / 19 DBA diagnostics runner.

Options:
  --report             Run standalone read-only health & slow-query report (default)
  --install-views      Install/update `dba_diag.*` reusable views (requires DDL role)
  --timeout-ms <ms>    Statement timeout in milliseconds for report mode (default: 15000)
  --help, -h           Show this help message

Connection configuration (standard libpq environment variables; never pass passwords as CLI args):
  PGHOST, PGPORT, PGDATABASE, PGUSER, PGSSLMODE, PGPASSFILE / PGPASSWORD

Examples:
  PGHOST=127.0.0.1 PGPORT=15432 PGUSER=dba_mcp_ro PGDATABASE=postgres \
    scripts/diagnostics/run-diagnostics.sh

  PGHOST=127.0.0.1 PGPORT=5432 PGUSER=postgres PGDATABASE=postgres \
    scripts/diagnostics/run-diagnostics.sh --install-views
EOF
}

while [ $# -gt 0 ]; do
    case "$1" in
        --report)
            MODE="report"
            shift
            ;;
        --install-views)
            MODE="install-views"
            shift
            ;;
        --timeout-ms)
            if [ -z "${2:-}" ] || ! [[ "$2" =~ ^[0-9]+$ ]]; then
                echo "[ERROR] --timeout-ms requires a positive integer" >&2
                exit 1
            fi
            STATEMENT_TIMEOUT_MS="$2"
            shift 2
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        --)
            shift
            PSQL_EXTRA_ARGS+=("$@")
            break
            ;;
        *)
            echo "[ERROR] Unknown argument: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if ! command -v psql >/dev/null 2>&1; then
    echo "[ERROR] psql binary not found in PATH" >&2
    exit 1
fi

if [ "$MODE" = "install-views" ]; then
    echo "[INFO] Installing/updating dba_diag diagnostic views..."
    if [ "${#PSQL_EXTRA_ARGS[@]}" -gt 0 ]; then
        psql -X -v ON_ERROR_STOP=1 -f "$VIEWS_SQL" "${PSQL_EXTRA_ARGS[@]}"
    else
        psql -X -v ON_ERROR_STOP=1 -f "$VIEWS_SQL"
    fi
    exit 0
fi

echo "[INFO] Running strictly read-only PG17/18/19 diagnostic report (statement_timeout=${STATEMENT_TIMEOUT_MS}ms)..."
READ_ONLY_OPTS="-c default_transaction_read_only=on -c statement_timeout=${STATEMENT_TIMEOUT_MS} -c lock_timeout=3000"
if [ -n "${PGOPTIONS:-}" ]; then
    READ_ONLY_OPTS="${PGOPTIONS} ${READ_ONLY_OPTS}"
fi

if [ "${#PSQL_EXTRA_ARGS[@]}" -gt 0 ]; then
    PGOPTIONS="$READ_ONLY_OPTS" psql -X -v ON_ERROR_STOP=1 -f "$REPORT_SQL" "${PSQL_EXTRA_ARGS[@]}"
else
    PGOPTIONS="$READ_ONLY_OPTS" psql -X -v ON_ERROR_STOP=1 -f "$REPORT_SQL"
fi
