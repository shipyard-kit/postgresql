# PostgreSQL 17 / 18 / 19 Slow-Query & DBA Diagnostics Toolkit

Reusable SQL diagnostic views, zero-DDL ad-hoc health reports, and Prometheus/exporter definitions engineered for **PostgreSQL 17, 18, and 19**.

## Included Assets

| File | Purpose | Privileges Needed |
| :--- | :--- | :--- |
| [`pg_health_report.sql`](pg_health_report.sql) | Standalone read-only diagnostic report (slow queries, disk-read hogs, outlier-adjusted cache hit ratio, `pg_stat_checkpointer`, bloat, unused/invalid/missing FK indexes, advisory lock pileups & long transactions) | `dba_mcp_ro` (read-only) |
| [`00-install-diagnostic-views.sql`](00-install-diagnostic-views.sql) | Installs reusable `dba_diag.*` views and grants read-only access to `dba_mcp_ro` | Admin / DDL role |
| [`run-diagnostics.sh`](run-diagnostics.sh) | Wrapper script enforcing `default_transaction_read_only=on` and `statement_timeout=15000` | `psql` client |
| [`monitoring/prometheus/postgres_exporter_queries.yaml`](../../monitoring/prometheus/postgres_exporter_queries.yaml) | Custom queries for `prometheuscommunity/postgres_exporter` (PG17/18/19 compatible) | `postgres_exporter` |
| [`monitoring/prometheus/postgresql-alerts.yaml`](../../monitoring/prometheus/postgresql-alerts.yaml) | Prometheus alerting rules for advisory lock waits, low cache hit ratio, slow query spikes, disk-read hogs, invalid indexes, high bloat, and long transactions | Prometheus / VictoriaMetrics |

## Quick Start

### 1. Run Standalone Read-Only Report (Zero DDL)

```bash
PGHOST=127.0.0.1 PGPORT=15432 PGUSER=dba_mcp_ro PGDATABASE=postgres \
  scripts/diagnostics/run-diagnostics.sh
```

### 2. Optional: Install `dba_diag.*` Views

```bash
PGHOST=127.0.0.1 PGPORT=15432 PGUSER=postgres PGDATABASE=postgres \
  scripts/diagnostics/run-diagnostics.sh --install-views
```

Once installed, `dba_mcp_ro` (and MCP tools like `postgres-mcp --access-mode=restricted`) can query:

- `SELECT * FROM dba_diag.v_top_slow_queries LIMIT 20;`
- `SELECT * FROM dba_diag.v_cache_hit_ratio;`
- `SELECT * FROM dba_diag.v_checkpointer_health;`
- `SELECT * FROM dba_diag.v_table_index_bloat LIMIT 20;`
- `SELECT * FROM dba_diag.v_unused_and_invalid_indexes;`
- `SELECT * FROM dba_diag.v_missing_fk_indexes;`
- `SELECT * FROM dba_diag.v_locks_and_long_tx;`

## PostgreSQL 17 / 18 / 19 Compatibility Notes

- **Checkpointer metrics**: Uses `pg_stat_checkpointer` (`num_timed`, `num_requested`, `write_time`, `sync_time`, `buffers_written`) introduced in PG17 and stable in PG18/19; never references legacy `pg_stat_bgwriter.checkpoints_timed`.
- **`pg_stat_statements`**: Uses columns stable across PG17–19 (`total_exec_time`, `mean_exec_time`, `max_exec_time`, `calls`, `rows`, `shared_blks_hit`, `shared_blks_read`, `temp_blks_written`).
- **Version-gated `pg_stat_io`**: `pg_health_report.sql` inspects `current_setting('server_version_num')::int` so PG18+/19 query `read_bytes`/`write_bytes` directly while PG17 computes `reads * op_bytes` without error.
- **Outlier-adjusted cache hit ratio**: Computes both overall DB buffer cache hit ratio and a ratio excluding the top-2 `shared_blks_read` queries, immediately isolating unbounded full-history `SUM(...)` queries from systemic `shared_buffers` sizing issues.
