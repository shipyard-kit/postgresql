-- 00-install-diagnostic-views.sql
-- Reusable, PG17 / PG18 / PG19 compatible DBA diagnostic views in schema `dba_diag`.
--
-- Features:
--   1. `dba_diag.v_top_slow_queries`       - pg_stat_statements top slow / disk-read hog queries
--   2. `dba_diag.v_cache_hit_ratio`        - overall DB cache hit ratio + outlier-adjusted ratio
--   3. `dba_diag.v_checkpointer_health`    - PG17+ pg_stat_checkpointer + pg_stat_bgwriter health
--   4. `dba_diag.v_table_index_bloat`      - table/index sizes, dead-tuple bloat ratio, autovacuum lag
--   5. `dba_diag.v_unused_and_invalid_indexes` - unused (idx_scan = 0) & invalid (NOT indisvalid) indexes
--   6. `dba_diag.v_missing_fk_indexes`     - foreign keys lacking a valid leading covering index
--   7. `dba_diag.v_locks_and_long_tx`      - advisory-lock pileup, blocked PIDs, long transactions
--
-- Safe to re-run (idempotent `CREATE OR REPLACE VIEW`). Automatically grants
-- read-only access to `dba_mcp_ro` if that role exists.

CREATE SCHEMA IF NOT EXISTS dba_diag;

COMMENT ON SCHEMA dba_diag IS
    'Read-only DBA observability and slow-query diagnostic views (PG17/18/19 compatible)';

-- ---------------------------------------------------------------------------
-- 1. PG17/18/19 Checkpointer & BGWriter Health (uses pg_stat_checkpointer)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW dba_diag.v_checkpointer_health AS
SELECT
    c.num_timed AS checkpoints_timed,
    c.num_requested AS checkpoints_requested,
    c.restartpoints_timed,
    c.restartpoints_req,
    c.restartpoints_done,
    c.buffers_written AS checkpointer_buffers_written,
    b.buffers_clean AS bgwriter_buffers_clean,
    b.maxwritten_clean AS bgwriter_maxwritten_clean,
    b.buffers_alloc AS bgwriter_buffers_alloc,
    c.stats_reset AS checkpointer_stats_reset,
    b.stats_reset AS bgwriter_stats_reset,
    CURRENT_SETTING('server_version') AS pg_server_version,
    CURRENT_SETTING('server_version_num')::INTEGER AS server_version_num,
    ROUND(
        100.0 * c.num_requested / NULLIF(c.num_timed + c.num_requested, 0),
        2
    ) AS requested_checkpoint_pct,
    ROUND(c.write_time::NUMERIC, 2) AS checkpoint_write_time_ms,
    ROUND(c.sync_time::NUMERIC, 2) AS checkpoint_sync_time_ms
FROM pg_stat_checkpointer AS c
CROSS JOIN pg_stat_bgwriter AS b;

-- ---------------------------------------------------------------------------
-- 2. Table & Index Bloat / Dead-Tuple Ratio
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW dba_diag.v_table_index_bloat AS
SELECT
    s.schemaname AS schema_name,
    s.relname AS table_name,
    s.n_live_tup AS live_tuples,
    s.n_dead_tup AS dead_tuples,
    s.seq_scan,
    s.idx_scan,
    s.n_mod_since_analyze,
    s.last_vacuum,
    s.last_autovacuum,
    s.last_analyze,
    s.last_autoanalyze,
    ROUND(
        100.0 * s.n_dead_tup / NULLIF(s.n_live_tup + s.n_dead_tup, 0),
        2
    ) AS dead_tuple_pct,
    PG_RELATION_SIZE(s.relid) AS heap_bytes,
    PG_INDEXES_SIZE(s.relid) AS indexes_bytes,
    PG_TOTAL_RELATION_SIZE(s.relid) AS total_bytes,
    PG_SIZE_PRETTY(PG_TOTAL_RELATION_SIZE(s.relid)) AS total_size,
    ROUND(
        100.0 * s.idx_scan / NULLIF(s.seq_scan + s.idx_scan, 0),
        2
    ) AS idx_scan_pct
FROM pg_stat_user_tables AS s
ORDER BY PG_TOTAL_RELATION_SIZE(s.relid) DESC;

-- ---------------------------------------------------------------------------
-- 3. Unused Indexes (idx_scan = 0) & Invalid Indexes (NOT indisvalid)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW dba_diag.v_unused_and_invalid_indexes AS
SELECT
    n.nspname AS schema_name,
    t.relname AS table_name,
    c.relname AS index_name,
    i.indisvalid AS is_valid,
    i.indisready AS is_ready,
    i.indisunique AS is_unique,
    i.indisprimary AS is_primary,
    CASE
        WHEN NOT i.indisvalid THEN 'INVALID_INDEX'
        ELSE 'UNUSED_INDEX'
    END AS finding_type,
    COALESCE(s.idx_scan, 0) AS idx_scan,
    PG_RELATION_SIZE(c.oid) AS index_bytes,
    PG_SIZE_PRETTY(PG_RELATION_SIZE(c.oid)) AS index_size,
    PG_GET_INDEXDEF(c.oid) AS index_definition
FROM pg_index AS i
INNER JOIN pg_class AS c ON i.indexrelid = c.oid
INNER JOIN pg_class AS t ON i.indrelid = t.oid
INNER JOIN pg_namespace AS n ON c.relnamespace = n.oid
LEFT JOIN pg_stat_user_indexes AS s ON c.oid = s.indexrelid
WHERE n.nspname NOT IN ('pg_catalog', 'information_schema', 'pg_toast')
  AND (
      NOT i.indisvalid
      OR (
          COALESCE(s.idx_scan, 0) = 0
          AND NOT i.indisunique
          AND NOT i.indisprimary
          AND NOT EXISTS (
              SELECT 1
              FROM pg_constraint AS con
              WHERE con.conindid = c.oid
          )
      )
  )
ORDER BY
    CASE WHEN NOT i.indisvalid THEN 0 ELSE 1 END ASC,
    PG_RELATION_SIZE(c.oid) DESC;

-- ---------------------------------------------------------------------------
-- 4. Missing Foreign Key Covering Indexes (pg_constraint vs pg_index)
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW dba_diag.v_missing_fk_indexes AS
WITH fk_constraints AS (
    SELECT
        con.oid AS constraint_oid,
        con.conname AS constraint_name,
        con.conrelid AS table_oid,
        n.nspname AS schema_name,
        c.relname AS table_name,
        con.confrelid AS referenced_table_oid,
        rn.nspname AS referenced_schema,
        rc.relname AS referenced_table,
        con.conkey AS fk_attnums,
        ARRAY_LENGTH(con.conkey, 1) AS fk_col_count
    FROM pg_constraint AS con
    INNER JOIN pg_class AS c ON con.conrelid = c.oid
    INNER JOIN pg_namespace AS n ON c.relnamespace = n.oid
    INNER JOIN pg_class AS rc ON con.confrelid = rc.oid
    INNER JOIN pg_namespace AS rn ON rc.relnamespace = rn.oid
    WHERE con.contype = 'f'
      AND n.nspname NOT IN ('pg_catalog', 'information_schema')
)

SELECT
    fk.schema_name,
    fk.table_name,
    fk.constraint_name,
    (
        SELECT
            STRING_AGG(
                a.attname,
                ', '
                ORDER BY ord.pos
            )
        FROM UNNEST(fk.fk_attnums) WITH ORDINALITY AS ord (attnum, pos)
        INNER JOIN pg_attribute AS a
            ON ord.attnum = a.attnum AND a.attrelid = fk.table_oid
    ) AS fk_columns,
    fk.referenced_schema || '.' || fk.referenced_table AS referenced_table,
    PG_TOTAL_RELATION_SIZE(fk.table_oid) AS table_total_bytes,
    PG_SIZE_PRETTY(PG_TOTAL_RELATION_SIZE(fk.table_oid)) AS table_total_size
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
ORDER BY PG_TOTAL_RELATION_SIZE(fk.table_oid) DESC, fk.schema_name ASC, fk.table_name ASC;

-- ---------------------------------------------------------------------------
-- 5. Active Locks, Advisory-Lock Pileup & Long-Running Transactions
-- ---------------------------------------------------------------------------
CREATE OR REPLACE VIEW dba_diag.v_locks_and_long_tx AS
WITH advisory_counts AS (
    SELECT
        pid,
        COUNT(*) FILTER (WHERE locktype = 'advisory' AND granted) AS advisory_locks_granted,
        COUNT(*) FILTER (WHERE locktype = 'advisory' AND NOT granted) AS advisory_locks_waiting,
        COUNT(*) FILTER (WHERE NOT granted) AS total_locks_waiting
    FROM pg_locks
    GROUP BY pid
)

SELECT
    a.pid,
    a.datname AS database_name,
    a.usename AS role_name,
    a.application_name,
    a.state,
    a.wait_event_type,
    a.wait_event,
    PG_BLOCKING_PIDS(a.pid) AS blocking_pids,
    COALESCE(l.advisory_locks_granted, 0) AS advisory_locks_granted,
    COALESCE(l.advisory_locks_waiting, 0) AS advisory_locks_waiting,
    COALESCE(l.total_locks_waiting, 0) AS total_locks_waiting,
    ROUND(EXTRACT(EPOCH FROM (CLOCK_TIMESTAMP() - a.xact_start))::NUMERIC, 2) AS xact_duration_sec,
    ROUND(EXTRACT(EPOCH FROM (CLOCK_TIMESTAMP() - a.query_start))::NUMERIC, 2) AS query_duration_sec,
    LEFT(REGEXP_REPLACE(COALESCE(a.query, ''), '\s+', ' ', 'g'), 240) AS query_sample
FROM pg_stat_activity AS a
LEFT JOIN advisory_counts AS l ON a.pid = l.pid
WHERE a.pid != PG_BACKEND_PID()
  AND (
      COALESCE(l.total_locks_waiting, 0) > 0
      OR COALESCE(l.advisory_locks_granted, 0) > 0
      OR a.state = 'idle in transaction'
      OR (a.xact_start IS NOT NULL AND CLOCK_TIMESTAMP() - a.xact_start > INTERVAL '30 seconds')
  )
ORDER BY
    COALESCE(l.advisory_locks_waiting, 0) DESC,
    COALESCE(l.total_locks_waiting, 0) DESC,
    xact_duration_sec DESC NULLS LAST;

-- ---------------------------------------------------------------------------
-- 6 & 7. pg_stat_statements Views (installed conditionally when extension exists)
-- ---------------------------------------------------------------------------
DO $$
BEGIN
    IF TO_REGCLASS('pg_stat_statements') IS NOT NULL THEN
        EXECUTE $v_slow$
            CREATE OR REPLACE VIEW dba_diag.v_top_slow_queries AS
            WITH totals AS (
                SELECT
                    NULLIF(SUM(total_exec_time), 0) AS all_exec_time_ms,
                    NULLIF(SUM(shared_blks_read), 0) AS all_shared_blks_read
                FROM pg_stat_statements
            )
            SELECT
                s.queryid,
                d.datname AS database_name,
                r.rolname AS role_name,
                s.calls,
                ROUND(s.total_exec_time::NUMERIC, 2) AS total_exec_time_ms,
                ROUND(s.mean_exec_time::NUMERIC, 2) AS mean_exec_time_ms,
                ROUND(s.max_exec_time::NUMERIC, 2) AS max_exec_time_ms,
                ROUND((100.0 * s.total_exec_time / t.all_exec_time_ms)::NUMERIC, 2) AS exec_time_pct,
                s.rows,
                ROUND((s.rows::NUMERIC / NULLIF(s.calls, 0)), 2) AS rows_per_call,
                s.shared_blks_hit,
                s.shared_blks_read,
                ROUND((100.0 * s.shared_blks_read / t.all_shared_blks_read)::NUMERIC, 2) AS disk_read_pct,
                ROUND(
                    (100.0 * s.shared_blks_hit / NULLIF(s.shared_blks_hit + s.shared_blks_read, 0))::NUMERIC,
                    2
                ) AS blk_hit_ratio_pct,
                s.temp_blks_written,
                LEFT(REGEXP_REPLACE(s.query, '\s+', ' ', 'g'), 280) AS query_sample
            FROM pg_stat_statements AS s
            CROSS JOIN totals AS t
            LEFT JOIN pg_database AS d ON d.oid = s.dbid
            LEFT JOIN pg_roles AS r ON r.oid = s.userid
            ORDER BY s.total_exec_time DESC
        $v_slow$;

        EXECUTE $v_cache$
            CREATE OR REPLACE VIEW dba_diag.v_cache_hit_ratio AS
            WITH ranked_reads AS (
                SELECT
                    dbid,
                    shared_blks_hit,
                    shared_blks_read,
                    ROW_NUMBER() OVER (PARTITION BY dbid ORDER BY shared_blks_read DESC) AS read_rank
                FROM pg_stat_statements
            ),
            pgss_agg AS (
                SELECT
                    dbid,
                    SUM(shared_blks_hit) AS pgss_blks_hit,
                    SUM(shared_blks_read) AS pgss_blks_read,
                    SUM(shared_blks_hit) FILTER (WHERE read_rank > 2) AS excl_top2_blks_hit,
                    SUM(shared_blks_read) FILTER (WHERE read_rank > 2) AS excl_top2_blks_read,
                    SUM(shared_blks_read) FILTER (WHERE read_rank <= 2) AS top2_outlier_blks_read
                FROM ranked_reads
                GROUP BY dbid
            )
            SELECT
                db.datname AS database_name,
                db.blks_hit AS db_blks_hit,
                db.blks_read AS db_blks_read,
                ROUND(
                    (100.0 * db.blks_hit / NULLIF(db.blks_hit + db.blks_read, 0))::NUMERIC,
                    2
                ) AS overall_cache_hit_pct,
                ROUND(
                    (100.0 * p.pgss_blks_hit / NULLIF(p.pgss_blks_hit + p.pgss_blks_read, 0))::NUMERIC,
                    2
                ) AS pgss_cache_hit_pct,
                ROUND(
                    (100.0 * p.excl_top2_blks_hit / NULLIF(p.excl_top2_blks_hit + p.excl_top2_blks_read, 0))::NUMERIC,
                    2
                ) AS excl_top2_outliers_cache_hit_pct,
                COALESCE(p.top2_outlier_blks_read, 0) AS top2_outlier_blks_read,
                ROUND(
                    (100.0 * COALESCE(p.top2_outlier_blks_read, 0) / NULLIF(p.pgss_blks_read, 0))::NUMERIC,
                    2
                ) AS top2_outliers_disk_read_share_pct
            FROM pg_stat_database AS db
            INNER JOIN pg_database AS d ON db.datid = d.oid
            LEFT JOIN pgss_agg AS p ON db.datid = p.dbid
            WHERE NOT d.datistemplate
            ORDER BY db.datname
        $v_cache$;

        RAISE NOTICE 'Installed pg_stat_statements views: dba_diag.v_top_slow_queries, dba_diag.v_cache_hit_ratio';
    ELSE
        EXECUTE $v_cache_fallback$
            CREATE OR REPLACE VIEW dba_diag.v_cache_hit_ratio AS
            SELECT
                db.datname AS database_name,
                db.blks_hit AS db_blks_hit,
                db.blks_read AS db_blks_read,
                ROUND(
                    (100.0 * db.blks_hit / NULLIF(db.blks_hit + db.blks_read, 0))::NUMERIC,
                    2
                ) AS overall_cache_hit_pct,
                NULL::NUMERIC AS pgss_cache_hit_pct,
                NULL::NUMERIC AS excl_top2_outliers_cache_hit_pct,
                0::BIGINT AS top2_outlier_blks_read,
                NULL::NUMERIC AS top2_outliers_disk_read_share_pct
            FROM pg_stat_database AS db
            INNER JOIN pg_database AS d ON db.datid = d.oid
            WHERE NOT d.datistemplate
            ORDER BY db.datname
        $v_cache_fallback$;

        RAISE NOTICE 'pg_stat_statements not installed; created fallback dba_diag.v_cache_hit_ratio (enable shared_preload_libraries=pg_stat_statements for query-level views)';
    END IF;
END
$$;

-- Automatically grant read-only access to `dba_mcp_ro` if present
DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'dba_mcp_ro') THEN
        GRANT USAGE ON SCHEMA dba_diag TO dba_mcp_ro;
        GRANT SELECT ON ALL TABLES IN SCHEMA dba_diag TO dba_mcp_ro;
        RAISE NOTICE 'Granted USAGE + SELECT on dba_diag views to dba_mcp_ro';
    END IF;
END
$$;
