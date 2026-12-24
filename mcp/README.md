# Read-Only PostgreSQL DBA MCP Integration

This directory provides a **strictly read-only** PostgreSQL DBA Model Context Protocol (MCP) setup compatible with **PostgreSQL 17, 18, and 19**.

It follows the **Three-Role Separation of Duties** model:

| Role Class | Responsibility | Prohibited Capabilities |
| :--- | :--- | :--- |
| **Admin / Migration** | Schema DDL, backup/restore, extension lifecycle | Never used by daily app traffic or AI MCP sessions |
| **Application DML** | Service-scoped read/write on owned tables | No `SUPERUSER`, `CREATEROLE`, `BYPASSRLS` |
| **Audit / DBA MCP (`dba_mcp_ro`)** | Read-only catalog, `pg_stat_statements`, `pg_locks`, `pg_stat_checkpointer`, `dba_diag.*` | No writes, no DDL, no `pg_read_all_data`, no server file/program access |

## 1. Bootstrap the `dba_mcp_ro` Role

Run the idempotent bootstrap script as a DBA administrator against your target database (no password is ever stored in SQL or Git):

```bash
psql -X -v ON_ERROR_STOP=1 \
  -h "${PGHOST}" -p "${PGPORT:-5432}" -U "${PGADMIN_USER:-postgres}" -d "${PGDATABASE}" \
  -f mcp/sql/01-bootstrap-dba-mcp-ro.sql
```

Optionally install the `dba_diag` diagnostic views first (see `scripts/diagnostics/00-install-diagnostic-views.sql`) so `dba_mcp_ro` automatically receives `USAGE` and `SELECT` on `dba_diag`.

### Set a SCRAM-SHA-256 Password Out-of-Band

PostgreSQL 18 and 19 deprecate/remove MD5 password authentication. Always provision `dba_mcp_ro` credentials via Vault or interactive `\password` with `password_encryption = 'scram-sha-256'`:

```bash
# Interactive (password never appears in shell history or process args)
psql -h "${PGHOST}" -p "${PGPORT:-5432}" -U "${PGADMIN_USER:-postgres}" -d "${PGDATABASE}" \
  -c "SET password_encryption = 'scram-sha-256';" \
  -c "\password dba_mcp_ro"
```

### Verify Role Boundaries

```bash
psql -X -v ON_ERROR_STOP=1 \
  -h "${PGHOST}" -p "${PGPORT:-5432}" -U "${PGADMIN_USER:-postgres}" -d "${PGDATABASE}" \
  -f mcp/sql/02-verify-dba-mcp-ro.sql
```

You should also confirm negative (deny) behavior by connecting as `dba_mcp_ro`:

```bash
# Expected: ERROR: cannot execute CREATE TABLE in a read-only transaction (or permission denied)
psql "${POSTGRES_DBA_MCP_URI}" -c "CREATE TABLE _ro_deny_test(id int);"
```

## 2. Configure Crystal DBA `postgres-mcp` (Restricted Read-Only Mode)

Crystal DBA [`postgres-mcp`](https://github.com/crystaldba/postgres-mcp) supports `--access-mode=restricted`, which enforces read-only transactions and execution bounds at the MCP server layer in addition to PostgreSQL role privileges.

### Option A: `uvx` (Local CLI / IDE / Claude / Cursor / Codex)

1. Export the connection URI in your runtime environment (sourced from Vault; never committed to disk):

   ```bash
   export POSTGRES_DBA_MCP_URI="postgresql://dba_mcp_ro:<runtime-secret>@127.0.0.1:15432/<dbname>?sslmode=require&application_name=dba_mcp_ro"
   ```

   *(If connecting through the repo's Stunnel client on `127.0.0.1:15432`, TLS is terminated by Stunnel; use `sslmode=verify-full` for direct TLS endpoints.)*

2. Copy one of the sanitized configuration templates:
   - IDE / JSON clients (Claude Desktop, Cursor, Antigravity): [`mcp/config/postgres-mcp.claude-cursor.json.example`](config/postgres-mcp.claude-cursor.json.example)
   - Codex / TOML clients: [`mcp/config/postgres-mcp.codex.toml.example`](config/postgres-mcp.codex.toml.example)

### Option B: Containerized `postgres-mcp` (No Local Python Needed)

```bash
docker run --rm -i \
  -e DATABASE_URI="${POSTGRES_DBA_MCP_URI}" \
  crystaldba/postgres-mcp \
  --access-mode=restricted
```

## 3. Security Guardrails Summary

- **Never** grant `SUPERUSER`, `pg_read_all_data`, `pg_write_all_data`, `pg_read_server_files`, `pg_write_server_files`, or `pg_execute_server_program` to `dba_mcp_ro`.
- **Never** grant blanket `SELECT` on schemas holding user credentials, MFA secrets, OAuth tokens, or payment PII.
- `default_transaction_read_only = on` is defense-in-depth; actual enforcement comes from absent write/DDL/owner grants.
- Connection limit (`5`), `statement_timeout = 15s`, `lock_timeout = 3s`, `idle_in_transaction_session_timeout = 30s`, and `temp_file_limit = 64MB` prevent runaway diagnostic queries from starving production workloads.
- Ensure `shared_preload_libraries` includes `pg_stat_statements` (see `deploy/docker/postgresql.conf`) so slow-query analysis works on PG 17, 18, and 19.
