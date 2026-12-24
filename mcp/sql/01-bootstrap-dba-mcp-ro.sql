-- 01-bootstrap-dba-mcp-ro.sql
-- Idempotent bootstrap for a strictly read-only DBA MCP role (`dba_mcp_ro`).
-- Compatible with PostgreSQL 17, 18, and 19 (SCRAM-SHA-256 only; zero MD5).
--
-- Security model (Three-Role Separation of Duties):
--   1. Role attributes: LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION
--      NOBYPASSRLS INHERIT CONNECTION LIMIT 5.
--   2. Grants ONLY monitoring/stats roles (`pg_monitor`, `pg_read_all_stats`)
--      plus optional read access to `dba_diag` views if that schema exists.
--   3. Intentionally does NOT grant `pg_read_all_data`, `pg_read_server_files`,
--      `pg_write_server_files`, `pg_execute_server_program`, or blanket SELECT
--      on application tables (protects password hashes, MFA, sessions, billing).
--   4. Session guardrails (`default_transaction_read_only = on`, timeouts,
--      `temp_file_limit`) act as defense-in-depth on top of missing write grants.
--   5. Password is NEVER embedded in this file. Set or rotate it out-of-band
--      via Vault or `psql` `\password dba_mcp_ro` using `scram-sha-256`.

SET password_encryption = 'scram-sha-256';

DO $$
DECLARE
    v_role CONSTANT TEXT := 'dba_mcp_ro';
    v_db   CONSTANT TEXT := CURRENT_DATABASE();
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = v_role) THEN
        EXECUTE FORMAT(
            'CREATE ROLE %I WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS INHERIT CONNECTION LIMIT 5',
            v_role
        );
        RAISE NOTICE 'Created read-only DBA MCP role: %', v_role;
    ELSE
        EXECUTE FORMAT(
            'ALTER ROLE %I WITH LOGIN NOSUPERUSER NOCREATEDB NOCREATEROLE NOREPLICATION NOBYPASSRLS INHERIT CONNECTION LIMIT 5',
            v_role
        );
        RAISE NOTICE 'Reconciled attributes on existing role: %', v_role;
    END IF;

    -- Defense-in-depth session guardrails
    EXECUTE FORMAT('ALTER ROLE %I SET default_transaction_read_only = on', v_role);
    EXECUTE FORMAT('ALTER ROLE %I SET statement_timeout = %L', v_role, '15s');
    EXECUTE FORMAT('ALTER ROLE %I SET lock_timeout = %L', v_role, '3s');
    EXECUTE FORMAT('ALTER ROLE %I SET idle_in_transaction_session_timeout = %L', v_role, '30s');
    EXECUTE FORMAT('ALTER ROLE %I SET temp_file_limit = %L', v_role, '64MB');

    -- Strictly read-only catalog & stats visibility (never pg_read_all_data)
    EXECUTE FORMAT('GRANT pg_monitor TO %I', v_role);
    EXECUTE FORMAT('GRANT pg_read_all_stats TO %I', v_role);

    -- Explicitly revoke forbidden high-privilege predefined roles if previously attached
    IF PG_HAS_ROLE(v_role, 'pg_read_all_data', 'MEMBER') THEN
        EXECUTE FORMAT('REVOKE pg_read_all_data FROM %I', v_role);
    END IF;
    IF PG_HAS_ROLE(v_role, 'pg_write_all_data', 'MEMBER') THEN
        EXECUTE FORMAT('REVOKE pg_write_all_data FROM %I', v_role);
    END IF;
    IF PG_HAS_ROLE(v_role, 'pg_read_server_files', 'MEMBER') THEN
        EXECUTE FORMAT('REVOKE pg_read_server_files FROM %I', v_role);
    END IF;
    IF PG_HAS_ROLE(v_role, 'pg_write_server_files', 'MEMBER') THEN
        EXECUTE FORMAT('REVOKE pg_write_server_files FROM %I', v_role);
    END IF;
    IF PG_HAS_ROLE(v_role, 'pg_execute_server_program', 'MEMBER') THEN
        EXECUTE FORMAT('REVOKE pg_execute_server_program FROM %I', v_role);
    END IF;

    -- Allow connection to current database, revoke DDL / temp-object creation
    EXECUTE FORMAT('GRANT CONNECT ON DATABASE %I TO %I', v_db, v_role);
    EXECUTE FORMAT('REVOKE CREATE, TEMP ON DATABASE %I FROM %I', v_db, v_role);
    EXECUTE FORMAT('REVOKE CREATE ON SCHEMA public FROM %I', v_role);

    -- If the diagnostics view schema exists, grant read-only access to it
    IF EXISTS (SELECT 1 FROM pg_namespace WHERE nspname = 'dba_diag') THEN
        EXECUTE FORMAT('GRANT USAGE ON SCHEMA dba_diag TO %I', v_role);
        EXECUTE FORMAT('GRANT SELECT ON ALL TABLES IN SCHEMA dba_diag TO %I', v_role);
        RAISE NOTICE 'Granted read-only access on schema dba_diag to %', v_role;
    END IF;
END
$$;

COMMENT ON ROLE dba_mcp_ro IS
    'Strictly read-only DBA MCP & observability role (PG17/18/19, SCRAM-SHA-256, no business data writes)';
