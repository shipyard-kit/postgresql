-- 02-verify-dba-mcp-ro.sql
-- Read-only verification of `dba_mcp_ro` security boundaries.
-- Compatible with PostgreSQL 17, 18, and 19.
-- Raises an exception (non-zero exit with `psql -v ON_ERROR_STOP=1`) on any violation.

DO $$
DECLARE
    v_role CONSTANT TEXT := 'dba_mcp_ro';
    v_rec RECORD;
    v_has_pg_monitor BOOLEAN;
    v_has_pg_read_all_stats BOOLEAN;
    v_has_forbidden BOOLEAN;
    v_cfg TEXT[];
    v_md5_count INTEGER := 0;
BEGIN
    SELECT
        rolcanlogin,
        rolsuper,
        rolcreatedb,
        rolcreaterole,
        rolreplication,
        rolbypassrls,
        rolinherit,
        rolconnlimit,
        rolconfig
    INTO v_rec
    FROM pg_roles
    WHERE rolname = v_role;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Verification failed: role % does not exist', v_role;
    END IF;

    IF NOT v_rec.rolcanlogin THEN
        RAISE EXCEPTION 'Verification failed: % must have LOGIN enabled', v_role;
    END IF;
    IF v_rec.rolsuper OR v_rec.rolcreatedb OR v_rec.rolcreaterole
       OR v_rec.rolreplication OR v_rec.rolbypassrls THEN
        RAISE EXCEPTION 'Verification failed: % has forbidden privilege flags (super=%, createdb=%, createrole=%, repl=%, bypassrls=%)',
            v_role, v_rec.rolsuper, v_rec.rolcreatedb, v_rec.rolcreaterole, v_rec.rolreplication, v_rec.rolbypassrls;
    END IF;
    IF NOT v_rec.rolinherit THEN
        RAISE EXCEPTION 'Verification failed: % must have INHERIT enabled for pg_monitor', v_role;
    END IF;
    IF v_rec.rolconnlimit <= 0 OR v_rec.rolconnlimit > 20 THEN
        RAISE EXCEPTION 'Verification failed: % connection limit (%) outside safe range 1..20', v_role, v_rec.rolconnlimit;
    END IF;

    SELECT PG_HAS_ROLE(v_role, 'pg_monitor', 'MEMBER') INTO v_has_pg_monitor;
    SELECT PG_HAS_ROLE(v_role, 'pg_read_all_stats', 'MEMBER') INTO v_has_pg_read_all_stats;
    IF NOT v_has_pg_monitor OR NOT v_has_pg_read_all_stats THEN
        RAISE EXCEPTION 'Verification failed: % missing required monitoring role memberships (pg_monitor=%, pg_read_all_stats=%)',
            v_role, v_has_pg_monitor, v_has_pg_read_all_stats;
    END IF;

    SELECT (
        PG_HAS_ROLE(v_role, 'pg_read_all_data', 'MEMBER')
        OR PG_HAS_ROLE(v_role, 'pg_write_all_data', 'MEMBER')
        OR PG_HAS_ROLE(v_role, 'pg_read_server_files', 'MEMBER')
        OR PG_HAS_ROLE(v_role, 'pg_write_server_files', 'MEMBER')
        OR PG_HAS_ROLE(v_role, 'pg_execute_server_program', 'MEMBER')
    ) INTO v_has_forbidden;

    IF v_has_forbidden THEN
        RAISE EXCEPTION 'Verification failed: % is a member of a forbidden predefined role', v_role;
    END IF;

    v_cfg := COALESCE(v_rec.rolconfig, ARRAY[]::TEXT[]);
    IF NOT ('default_transaction_read_only=on' = ANY(v_cfg)) THEN
        RAISE EXCEPTION 'Verification failed: % missing default_transaction_read_only=on', v_role;
    END IF;
    IF NOT ('statement_timeout=15s' = ANY(v_cfg)) THEN
        RAISE EXCEPTION 'Verification failed: % missing statement_timeout=15s', v_role;
    END IF;
    IF NOT ('lock_timeout=3s' = ANY(v_cfg)) THEN
        RAISE EXCEPTION 'Verification failed: % missing lock_timeout=3s', v_role;
    END IF;

    -- Check SCRAM-SHA-256 readiness (PG18/PG19 deprecate/remove MD5) when pg_authid is readable
    IF HAS_TABLE_PRIVILEGE('pg_catalog.pg_authid', 'SELECT') THEN
        SELECT COUNT(*)
        INTO v_md5_count
        FROM pg_catalog.pg_authid
        WHERE rolname = v_role
          AND rolpassword IS NOT NULL
          AND rolpassword LIKE 'md5%';

        IF v_md5_count > 0 THEN
            RAISE EXCEPTION 'Verification failed: % uses legacy MD5 password verifier; rotate with scram-sha-256', v_role;
        END IF;
    END IF;

    RAISE NOTICE 'PASS: % satisfies all read-only DBA MCP security assertions (PostgreSQL server_version_num=%)',
        v_role, CURRENT_SETTING('server_version_num');
END
$$;
