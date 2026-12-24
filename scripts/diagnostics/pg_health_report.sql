-- pg_health_report.sql
-- Strictly read-only, zero-DDL diagnostic report for PostgreSQL 17, 18, and 19.
-- Safe to execute directly as `dba_mcp_ro` (no CREATE VIEW privileges required).
--
-- Usage:
--   PGOPTIONS="-c default_transaction_read_only=on -c statement_timeout=15000" \
--     psql -X -v ON_ERROR_STOP=1 -f scripts/diagnostics/pg_health_report.sql

\pset pager off
\pset null '<null>'

\echo '==============================================================================='
\echo '1. Server Overview, Version Compatibility & Security Posture (PG17/18/19)'
\echo '==============================================================================='
SELECT
    CURRENT_USER AS connected_role,
    CURRENT_DATABASE() AS database_name,
    CURRENT_SETTING('server_version') AS pg_server_version,
    CURRENT_SETTING('data_checksums') AS data_checksums,
    CURRENT_SETTING('password_encryption') AS password_encryption,
    CURRENT_SETTING('shared_buffers') AS shared_buffers,
    CURRENT_SETTING('effective_cache_size') AS effective_cache_size,
    CURRENT_SETTING('work_mem') AS work_mem,
    CURRENT_SETTING('max_connections') AS max_connections,
    CURRENT_SETTING('server_version_num')::INTEGER AS server_version_num,
    CASE
        WHEN CURRENT_SETTING('server_version_num')::INTEGER >= 180000
            THEN '/var/lib/postgresql/<major>/docker (PG18+ layout)'
        ELSE '/var/lib/postgresql/data (PG17 layout)'
    END AS expected_pgdata_layout,
    PG_SIZE_PRETTY(PG_DATABASE_SIZE(CURRENT_DATABASE())) AS current_db_size;

\echo ''
\echo '==============================================================================='
\echo '2. PG17/18/19 Checkpointer & BGWriter Health (pg_stat_checkpointer)'
\echo '==============================================================================='
SELECT
    c.num_timed AS checkpoints_timed,
    c.num_requested AS checkpoints_requested,
    c.buffers_written AS checkpointer_buffers_written,
    b.buffers_clean AS bgwriter_buffers_clean,
    b.maxwritten_clean,
    b.buffers_alloc,
    ROUND(
        100.0 * c.num_requested / NULLIF(c.num_timed + c.num_requested, 0),
        2
    ) AS requested_checkpoint_pct,
    ROUND(c.write_time::NUMERIC, 2) AS write_time_ms,
    ROUND(c.sync_time::NUMERIC, 2) AS sync_time_ms
FROM pg_stat_checkpointer AS c
CROSS JOIN pg_stat_bgwriter AS b;

\echo ''
\echo '==============================================================================='
\echo '3. Buffer Cache Hit Ratio (Overall + Outlier-Adjusted if pg_stat_statements)'
\echo '==============================================================================='
SELECT
    db.datname AS database_name,
    db.blks_hit,
    db.blks_read,
    db.xact_commit,
    db.xact_rollback,
    db.deadlocks,
    db.temp_files,
    ROUND(100.0 * db.blks_hit / NULLIF(db.blks_hit + db.blks_read, 0), 2) AS overall_cache_hit_pct,
    PG_SIZE_PRETTY(db.temp_bytes) AS temp_bytes
FROM pg_stat_database AS db
INNER JOIN pg_database AS d ON db.datid = d.oid
WHERE NOT d.datistemplate
ORDER BY db.datname;

-- Version-safe pg_stat_statements queries (only run if extension view is present)
SELECT TO_REGCLASS('pg_stat_statements') IS NOT NULL AS has_pgss \gset

\if :has_pgss
\echo ''
\echo '--- 3b. Outlier-Adjusted Cache Hit Ratio (Excluding Top-2 Disk-Read Queries) ---'
WITH ranked_reads AS (
    SELECT
        dbid,
        shared_blks_hit,
        shared_blks_read,
        ROW_NUMBER() OVER (PARTITION BY dbid ORDER BY shared_blks_read DESC) AS read_rank
    FROM pg_stat_statements
)
SELECT
    d.datname AS database_name,
    ROUND(
        (100.0 * SUM(r.shared_blks_hit) / NULLIF(SUM(r.shared_blks_hit + r.shared_blks_read), 0))::NUMERIC,
        2
    ) AS pgss_cache_hit_pct,
    ROUND(
        (
            100.0
            * SUM(r.shared_blks_hit) FILTER (WHERE r.read_rank > 2)
            / NULLIF(SUM(r.shared_blks_hit + r.shared_blks_read) FILTER (WHERE r.read_rank > 2), 0)
        )::NUMERIC,
        2
    ) AS excl_top2_cache_hit_pct,
    COALESCE(SUM(r.shared_blks_read) FILTER (WHERE r.read_rank <= 2), 0) AS top2_disk_blks_read,
    ROUND(
        (
            100.0
            * COALESCE(SUM(r.shared_blks_read) FILTER (WHERE r.read_rank <= 2), 0)
            / NULLIF(SUM(r.shared_blks_read), 0)
        )::NUMERIC,
        2
    ) AS top2_disk_read_share_pct
FROM ranked_reads AS r
INNER JOIN pg_database AS d ON d.oid = r.dbid
GROUP BY d.datname
ORDER BY d.datname;

\echo ''
\echo '==============================================================================='
\echo '4a. Top-10 Slow Queries by Total Execution Time (pg_stat_statements)'
\echo '==============================================================================='
WITH totals AS (
    SELECT NULLIF(SUM(total_exec_time), 0) AS all_exec_ms FROM pg_stat_statements
)
SELECT
    s.queryid,
    d.datname AS db,
    s.calls,
    ROUND(s.total_exec_time::NUMERIC, 2) AS total_ms,
    ROUND(s.mean_exec_time::NUMERIC, 2) AS mean_ms,
    ROUND((100.0 * s.total_exec_time / t.all_exec_ms)::NUMERIC, 2) AS exec_pct,
    s.shared_blks_read,
    LEFT(REGEXP_REPLACE(s.query, '\s+', ' ', 'g'), 140) AS query_sample
FROM pg_stat_statements AS s
CROSS JOIN totals AS t
LEFT JOIN pg_database AS d ON d.oid = s.dbid
ORDER BY s.total_exec_time DESC
LIMIT 10;

\echo ''
\echo '==============================================================================='
\echo '4b. Top-10 Queries by Mean Execution Time (calls >= 5)'
\echo '==============================================================================='
SELECT
    s.queryid,
    d.datname AS db,
    s.calls,
    ROUND(s.mean_exec_time::NUMERIC, 2) AS mean_ms,
    ROUND(s.max_exec_time::NUMERIC, 2) AS max_ms,
    ROUND(s.total_exec_time::NUMERIC, 2) AS total_ms,
    s.rows,
    LEFT(REGEXP_REPLACE(s.query, '\s+', ' ', 'g'), 140) AS query_sample
FROM pg_stat_statements AS s
LEFT JOIN pg_database AS d ON d.oid = s.dbid
WHERE s.calls >= 5
ORDER BY s.mean_exec_time DESC
LIMIT 10;

\echo ''
\echo '==============================================================================='
\echo '4c. Top-10 Queries by Call Frequency (Hot Loops / Lock Contention Candidates)'
\echo '==============================================================================='
SELECT
    s.queryid,
    d.datname AS db,
    s.calls,
    ROUND(s.mean_exec_time::NUMERIC, 2) AS mean_ms,
    ROUND(s.total_exec_time::NUMERIC, 2) AS total_ms,
    s.rows,
    LEFT(REGEXP_REPLACE(s.query, '\s+', ' ', 'g'), 140) AS query_sample
FROM pg_stat_statements AS s
LEFT JOIN pg_database AS d ON d.oid = s.dbid
ORDER BY s.calls DESC
LIMIT 10;

\echo ''
\echo '==============================================================================='
\echo '4d. Top-10 Disk-Read Hogs (shared_blks_read — catches unbounded full scans)'
\echo '==============================================================================='
WITH totals AS (
    SELECT NULLIF(SUM(shared_blks_read), 0) AS all_reads FROM pg_stat_statements
)
SELECT
    s.queryid,
    d.datname AS db,
    s.calls,
    s.shared_blks_read,
    s.shared_blks_hit,
    ROUND((100.0 * s.shared_blks_read / t.all_reads)::NUMERIC, 2) AS disk_read_pct,
    ROUND(
        (100.0 * s.shared_blks_hit / NULLIF(s.shared_blks_hit + s.shared_blks_read, 0))::NUMERIC,
        2
    ) AS hit_ratio_pct,
    LEFT(REGEXP_REPLACE(s.query, '\s+', ' ', 'g'), 140) AS query_sample
FROM pg_stat_statements AS s
CROSS JOIN totals AS t
LEFT JOIN pg_database AS d ON d.oid = s.dbid
WHERE s.shared_blks_read > 0
ORDER BY s.shared_blks_read DESC
LIMIT 10;
\else
\echo ''
\echo 'INFO: pg_stat_statements is not installed in this database; skipping Sections 3b & 4a-4d.'
\endif

-- PG18+ pg_stat_io byte-level I/O summary (version-gated so PG17 never errors)
SELECT CURRENT_SETTING('server_version_num')::INTEGER >= 180000 AS is_pg18_plus \gset
\if :is_pg18_plus
\echo ''
\echo '==============================================================================='
\echo '5. PG18+/PG19 I/O Summary (pg_stat_io read_bytes / write_bytes)'
\echo '==============================================================================='
SELECT
    backend_type,
    object,
    context,
    reads,
    PG_SIZE_PRETTY(COALESCE(read_bytes, 0)::BIGINT) AS read_volume,
    writes,
    PG_SIZE_PRETTY(COALESCE(write_bytes, 0)::BIGINT) AS write_volume,
    hits
FROM pg_stat_io
WHERE COALESCE(reads, 0) + COALESCE(writes, 0) > 0
ORDER BY COALESCE(read_bytes, 0) + COALESCE(write_bytes, 0) DESC
LIMIT 15;
\else
\echo ''
\echo '==============================================================================='
\echo '5. PG17 I/O Summary (pg_stat_io reads / writes * op_bytes)'
\echo '==============================================================================='
SELECT
    backend_type,
    object,
    context,
    reads,
    PG_SIZE_PRETTY((COALESCE(reads, 0) * COALESCE(op_bytes, 0))::BIGINT) AS read_volume,
    writes,
    PG_SIZE_PRETTY((COALESCE(writes, 0) * COALESCE(op_bytes, 0))::BIGINT) AS write_volume,
    hits
FROM pg_stat_io
WHERE COALESCE(reads, 0) + COALESCE(writes, 0) > 0
ORDER BY (COALESCE(reads, 0) + COALESCE(writes, 0)) * COALESCE(op_bytes, 0) DESC
LIMIT 15;
\endif

\echo ''
\echo '==============================================================================='
\echo '6. Top-15 Tables by Size & Dead-Tuple Bloat Ratio'
\echo '==============================================================================='
SELECT
    schemaname AS schema_name,
    relname AS table_name,
    PG_SIZE_PRETTY(PG_TOTAL_RELATION_SIZE(relid)) AS total_size,
    PG_SIZE_PRETTY(PG_INDEXES_SIZE(relid)) AS indexes_size,
    n_live_tup AS live_tup,
    n_dead_tup AS dead_tup,
    ROUND(100.0 * n_dead_tup / NULLIF(n_live_tup + n_dead_tup, 0), 2) AS dead_pct,
    seq_scan,
    idx_scan,
    last_autovacuum
FROM pg_stat_user_tables
ORDER BY PG_TOTAL_RELATION_SIZE(relid) DESC
LIMIT 15;

\echo ''
\echo '==============================================================================='
\echo '7. Invalid Indexes (NOT indisvalid) & Unused Indexes (idx_scan = 0)'
\echo '==============================================================================='
SELECT
    CASE WHEN NOT i.indisvalid THEN 'INVALID_INDEX' ELSE 'UNUSED_INDEX' END AS finding_type,
    n.nspname AS schema_name,
    t.relname AS table_name,
    c.relname AS index_name,
    COALESCE(s.idx_scan, 0) AS idx_scan,
    PG_SIZE_PRETTY(PG_RELATION_SIZE(c.oid)) AS index_size
FROM pg_index AS i
INNER JOIN pg_class AS c ON c.oid = i.indexrelid
INNER JOIN pg_class AS t ON t.oid = i.indrelid
INNER JOIN pg_namespace AS n ON n.oid = c.relnamespace
LEFT JOIN pg_stat_user_indexes AS s ON s.indexrelid = c.oid
WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
  AND (
      NOT i.indisvalid
      OR (
          COALESCE(s.idx_scan, 0) = 0
          AND NOT i.indisunique
          AND NOT i.indisprimary
          AND NOT EXISTS (SELECT 1 FROM pg_constraint AS con WHERE con.conindid = c.oid)
      )
  )
ORDER BY CASE WHEN NOT i.indisvalid THEN 0 ELSE 1 END, PG_RELATION_SIZE(c.oid) DESC
LIMIT 25;

\echo ''
\echo '==============================================================================='
\echo '8. Missing Foreign Key Covering Indexes (pg_constraint vs pg_index)'
\echo '==============================================================================='
WITH fk_constraints AS (
    SELECT
        con.conname AS constraint_name,
        con.conrelid AS table_oid,
        n.nspname AS schema_name,
        c.relname AS table_name,
        rn.nspname || '.' || rc.relname AS referenced_table,
        con.conkey AS fk_attnums,
        ARRAY_LENGTH(con.conkey, 1) AS fk_col_count
    FROM pg_constraint AS con
    INNER JOIN pg_class AS c ON c.oid = con.conrelid
    INNER JOIN pg_namespace AS n ON n.oid = c.relnamespace
    INNER JOIN pg_class AS rc ON rc.oid = con.confrelid
    INNER JOIN pg_namespace AS rn ON rn.oid = rc.relnamespace
    WHERE con.contype = 'f'
      AND n.nspname NOT IN ('pg_catalog', 'information_schema')
)
SELECT
    fk.schema_name,
    fk.table_name,
    fk.constraint_name,
    (
        SELECT STRING_AGG(a.attname, ', ' ORDER BY ord.pos)
        FROM UNNEST(fk.fk_attnums) WITH ORDINALITY AS ord (attnum, pos)
        INNER JOIN pg_attribute AS a
            ON a.attrelid = fk.table_oid AND a.attnum = ord.attnum
    ) AS fk_columns,
    fk.referenced_table,
    PG_SIZE_PRETTY(PG_TOTAL_RELATION_SIZE(fk.table_oid)) AS table_size
FROM fk_constraints AS fk
WHERE NOT EXISTS (
    SELECT 1
    FROM pg_index AS idx
    WHERE idx.indrelid = fk.table_oid
      AND idx.indisvalid
      AND idx.indisready
      AND idx.indpred IS NULL
      AND (STRING_TO_ARRAY(idx.indkey::TEXT, ' ')::SMALLINT[])[1:fk.fk_col_count] = fk.fk_attnums
)
ORDER BY PG_TOTAL_RELATION_SIZE(fk.table_oid) DESC, fk.schema_name, fk.table_name;

\echo ''
\echo '==============================================================================='
\echo '9. Active Locks, Advisory-Lock Pileup & Long Transactions'
\echo '==============================================================================='
WITH advisory_counts AS (
    SELECT
        pid,
        COUNT(*) FILTER (WHERE locktype = 'advisory' AND granted) AS adv_granted,
        COUNT(*) FILTER (WHERE locktype = 'advisory' AND NOT granted) AS adv_waiting,
        COUNT(*) FILTER (WHERE NOT granted) AS total_waiting
    FROM pg_locks
    GROUP BY pid
)
SELECT
    a.pid,
    a.datname AS db,
    a.usename AS role_name,
    a.state,
    a.wait_event_type,
    a.wait_event,
    PG_BLOCKING_PIDS(a.pid) AS blocking_pids,
    COALESCE(l.adv_granted, 0) AS adv_granted,
    COALESCE(l.adv_waiting, 0) AS adv_waiting,
    COALESCE(l.total_waiting, 0) AS total_waiting,
    ROUND(EXTRACT(EPOCH FROM (CLOCK_TIMESTAMP() - a.xact_start))::NUMERIC, 2) AS xact_sec,
    LEFT(REGEXP_REPLACE(COALESCE(a.query, ''), '\s+', ' ', 'g'), 140) AS query_sample
FROM pg_stat_activity AS a
LEFT JOIN advisory_counts AS l ON l.pid = a.pid
WHERE a.pid != PG_BACKEND_PID()
  AND (
      COALESCE(l.total_waiting, 0) > 0
      OR COALESCE(l.adv_granted, 0) > 0
      OR a.state = 'idle in transaction'
      OR (a.xact_start IS NOT NULL AND CLOCK_TIMESTAMP() - a.xact_start > INTERVAL '30 seconds')
  )
ORDER BY COALESCE(l.adv_waiting, 0) DESC, COALESCE(l.total_waiting, 0) DESC, xact_sec DESC NULLS LAST;
