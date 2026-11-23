-- Administrator-only, in-database snapshot BEFORE the three 20261025 migrations.
-- This script creates only web_backup_20261026; it never changes public tables.
-- Data: every existing migration target EXCEPT users (users rows are never read).
-- Metadata: all target columns/defaults, constraints, indexes, triggers, policies,
-- table/column ACLs, ownership and RLS flags; quota function and owned sequences.
-- The output contains counts only. Never expose this schema through the Data API.
-- Only postgres owns/has explicit access; privileged platform/DB administrators
-- retain their inherent administrative access. No browser/service role is granted.
-- Re-running verifies the ORIGINAL snapshot and never replaces it with newer data.
-- This is not an external backup/PITR or an automatic rollback script. It resides
-- in the same database, excludes users data, and does not capture unrelated objects,
-- Auth/Storage files, external settings, or writes committed after its snapshot.
BEGIN ISOLATION LEVEL REPEATABLE READ;
SET LOCAL statement_timeout = '60s';
SET LOCAL lock_timeout = '5s';
SET LOCAL search_path = pg_catalog, pg_temp;
-- Fail instead of silently copying an RLS-filtered subset if privileges are wrong.
SET LOCAL row_security = off;

DO $backup$
DECLARE
  backup_schema constant text := 'web_backup_20261026';
  backup_version constant text := 'web-repair-20261026-v1';
  targets constant text[] := ARRAY[
    'users','tasks','diaries','submissions','task_plans','questions',
    'ruankao_questions','ruankao_attempts','ruankao_wrong_book',
    'ruankao_notes','ruankao_checkins','ruankao_knowledge',
    'code_workspaces','web_ai_usage'
  ];
  administrator oid;
  namespace_record record;
  target text;
  source_oid oid;
  source_record record;
  item record;
  privilege_record record;
  source_count bigint;
  copied_count bigint;
  verified_count bigint;
  matching_manifests bigint;
  backup_table text;
  sequence_state jsonb;
BEGIN
  IF current_user <> 'postgres' THEN
    RAISE EXCEPTION 'Backup requires current_user=postgres; no changes made';
  END IF;
  SELECT oid INTO STRICT administrator FROM pg_roles WHERE rolname = 'postgres';
  SELECT oid, nspowner, nspacl INTO namespace_record
    FROM pg_namespace WHERE nspname = backup_schema;

  IF FOUND THEN
    IF namespace_record.nspowner <> administrator
      OR to_regclass(format('%I.manifest', backup_schema)) IS NULL
      OR to_regclass(format('%I.inventory', backup_schema)) IS NULL
      OR to_regclass(format('%I.catalog_metadata', backup_schema)) IS NULL THEN
      RAISE EXCEPTION 'Backup schema already exists without the expected postgres-owned snapshot; refusing to overwrite';
    END IF;
    SELECT count(*) INTO matching_manifests FROM web_backup_20261026.manifest
      WHERE version = backup_version AND completed;
    IF matching_manifests <> 1 OR (SELECT count(*) FROM web_backup_20261026.manifest) <> 1
      OR (SELECT count(*) FROM web_backup_20261026.inventory) <> cardinality(targets) THEN
      RAISE EXCEPTION 'Existing backup manifest/inventory is incomplete or incompatible; refusing to overwrite';
    END IF;
    IF EXISTS (
      SELECT 1 FROM aclexplode(COALESCE(namespace_record.nspacl, acldefault('n', administrator))) a
      WHERE a.grantee <> administrator
    ) OR EXISTS (
      SELECT 1 FROM pg_class c
      WHERE c.relnamespace = namespace_record.oid
        AND (c.relowner <> administrator OR EXISTS (
          SELECT 1 FROM aclexplode(COALESCE(c.relacl, acldefault('r', c.relowner))) a
          WHERE a.grantee <> administrator
        ) OR EXISTS (
          SELECT 1 FROM pg_attribute att CROSS JOIN LATERAL aclexplode(att.attacl) a
          WHERE att.attrelid = c.oid AND a.grantee <> administrator
        ))
    ) THEN
      RAISE EXCEPTION 'Existing backup permissions are no longer administrator-only; investigate before continuing';
    END IF;
    FOR item IN SELECT * FROM web_backup_20261026.inventory WHERE data_table IS NOT NULL ORDER BY table_name LOOP
      IF item.table_name = 'users' THEN
        RAISE EXCEPTION 'Unexpected users data copy in backup inventory';
      END IF;
      EXECUTE format('SELECT count(*) FROM %I.%I', backup_schema, item.data_table) INTO verified_count;
      IF verified_count <> item.source_rows OR verified_count <> item.copied_rows THEN
        RAISE EXCEPTION 'Existing backup row-count verification failed for %', item.table_name;
      END IF;
    END LOOP;
    RAISE NOTICE 'Existing completed snapshot verified; no backup was overwritten';
    RETURN;
  END IF;

  -- Lock source definitions against concurrent DDL, while allowing normal writes.
  -- REPEATABLE READ keeps row copies/counts at one MVCC snapshot across tables.
  FOREACH target IN ARRAY targets LOOP
    source_oid := to_regclass(format('public.%I', target));
    IF source_oid IS NULL THEN
      IF target NOT IN ('code_workspaces','web_ai_usage') THEN
        RAISE EXCEPTION 'Required source table public.% is missing; backup aborted', target;
      END IF;
      CONTINUE;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_class WHERE oid = source_oid AND relkind IN ('r','p')) THEN
      RAISE EXCEPTION 'public.% is not a table; backup aborted', target;
    END IF;
    EXECUTE format('LOCK TABLE public.%I IN ACCESS SHARE MODE', target);
  END LOOP;

  EXECUTE format('CREATE SCHEMA %I AUTHORIZATION postgres', backup_schema);
  EXECUTE format('REVOKE ALL ON SCHEMA %I FROM PUBLIC, anon, authenticated, service_role', backup_schema);
  FOR privilege_record IN
    SELECT DISTINCT a.grantee FROM pg_namespace n
    CROSS JOIN LATERAL aclexplode(COALESCE(n.nspacl, acldefault('n', n.nspowner))) a
    WHERE n.nspname = backup_schema AND a.grantee <> administrator
  LOOP
    EXECUTE format('REVOKE ALL ON SCHEMA %I FROM %s CASCADE', backup_schema,
      CASE WHEN privilege_record.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(privilege_record.grantee)) END);
  END LOOP;
  CREATE TABLE web_backup_20261026.manifest (
    version text PRIMARY KEY,
    created_at timestamptz NOT NULL,
    database_name name NOT NULL,
    transaction_snapshot text NOT NULL,
    server_version text NOT NULL,
    completed boolean NOT NULL CHECK (completed)
  );
  CREATE TABLE web_backup_20261026.inventory (
    table_name name PRIMARY KEY,
    existed boolean NOT NULL,
    data_table name,
    source_rows bigint,
    copied_rows bigint,
    note text NOT NULL,
    CHECK (table_name <> 'users' OR (data_table IS NULL AND source_rows IS NULL AND copied_rows IS NULL))
  );
  CREATE TABLE web_backup_20261026.catalog_metadata (
    kind text NOT NULL,
    object_key text NOT NULL,
    definition jsonb NOT NULL,
    PRIMARY KEY(kind, object_key)
  );

  FOREACH target IN ARRAY targets LOOP
    source_oid := to_regclass(format('public.%I', target));
    IF source_oid IS NULL THEN
      INSERT INTO web_backup_20261026.inventory VALUES (target, false, NULL, NULL, NULL, 'Absent before migration; no data copy');
      CONTINUE;
    END IF;
    SELECT c.*, pg_get_userbyid(c.relowner) AS owner_name INTO STRICT source_record
      FROM pg_class c WHERE c.oid = source_oid;
    INSERT INTO web_backup_20261026.catalog_metadata VALUES ('table', 'public.' || target,
      jsonb_build_object(
        'schema', 'public', 'table', target, 'owner', source_record.owner_name,
        'kind', source_record.relkind, 'persistence', source_record.relpersistence,
        'rls_enabled', source_record.relrowsecurity, 'rls_forced', source_record.relforcerowsecurity,
        'acl_was_null', source_record.relacl IS NULL, 'raw_acl', source_record.relacl::text,
        'options', source_record.reloptions, 'comment', obj_description(source_oid, 'pg_class'),
        'columns', (SELECT jsonb_agg(jsonb_build_object(
          'name', a.attname, 'position', a.attnum, 'type', format_type(a.atttypid, a.atttypmod),
          'not_null', a.attnotnull, 'identity', a.attidentity, 'generated', a.attgenerated,
          'default_expression', pg_get_expr(d.adbin, d.adrelid, false),
          'collation', CASE WHEN a.attcollation <> 0 THEN a.attcollation::regcollation::text END,
          'raw_acl', a.attacl::text, 'comment', col_description(a.attrelid, a.attnum)
        ) ORDER BY a.attnum) FROM pg_attribute a
          LEFT JOIN pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
          WHERE a.attrelid = source_oid AND a.attnum > 0 AND NOT a.attisdropped),
        'constraints', COALESCE((SELECT jsonb_agg(jsonb_build_object(
          'name', c.conname, 'type', c.contype, 'validated', c.convalidated,
          'deferrable', c.condeferrable, 'initially_deferred', c.condeferred,
          'definition', pg_get_constraintdef(c.oid, false),
          'add_sql', format('ALTER TABLE public.%I ADD CONSTRAINT %I %s;', target, c.conname, pg_get_constraintdef(c.oid, false))
        ) ORDER BY c.conname) FROM pg_constraint c WHERE c.conrelid = source_oid), '[]'::jsonb),
        'indexes', COALESCE((SELECT jsonb_agg(jsonb_build_object(
          'name', ic.relname, 'definition', pg_get_indexdef(i.indexrelid),
          'valid', i.indisvalid, 'primary', i.indisprimary
        ) ORDER BY ic.relname) FROM pg_index i JOIN pg_class ic ON ic.oid = i.indexrelid
          WHERE i.indrelid = source_oid), '[]'::jsonb),
        'triggers', COALESCE((SELECT jsonb_agg(jsonb_build_object(
          'name', t.tgname, 'enabled', t.tgenabled, 'definition', pg_get_triggerdef(t.oid, false)
        ) ORDER BY t.tgname) FROM pg_trigger t WHERE t.tgrelid = source_oid AND NOT t.tgisinternal), '[]'::jsonb),
        'table_grants', COALESCE((SELECT jsonb_agg(jsonb_build_object(
          'grantor', pg_get_userbyid(a.grantor),
          'grantee', CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END,
          'privilege', a.privilege_type, 'grantable', a.is_grantable
        ) ORDER BY a.grantee, a.privilege_type)
          FROM aclexplode(COALESCE(source_record.relacl, acldefault('r', source_record.relowner))) a), '[]'::jsonb),
        'column_grants', COALESCE((SELECT jsonb_agg(jsonb_build_object(
          'column', att.attname, 'grantor', pg_get_userbyid(a.grantor),
          'grantee', CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END,
          'privilege', a.privilege_type, 'grantable', a.is_grantable
        ) ORDER BY att.attnum, a.grantee, a.privilege_type)
          FROM pg_attribute att CROSS JOIN LATERAL aclexplode(att.attacl) a
          WHERE att.attrelid = source_oid AND att.attnum > 0 AND NOT att.attisdropped), '[]'::jsonb)
      ));

    FOR item IN SELECT * FROM pg_policy WHERE polrelid = source_oid ORDER BY polname LOOP
      INSERT INTO web_backup_20261026.catalog_metadata VALUES ('policy', 'public.' || target || '.' || item.polname,
        jsonb_build_object(
          'schema', 'public', 'table', target, 'name', item.polname,
          'permissive', item.polpermissive, 'command', item.polcmd,
          'roles', (SELECT jsonb_agg(CASE WHEN role_id = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(role_id) END ORDER BY role_id)
            FROM unnest(item.polroles) role_id),
          'using', pg_get_expr(item.polqual, item.polrelid, false),
          'with_check', pg_get_expr(item.polwithcheck, item.polrelid, false),
          'create_sql', format('CREATE POLICY %I ON public.%I AS %s FOR %s TO %s%s%s;',
            item.polname, target, CASE WHEN item.polpermissive THEN 'PERMISSIVE' ELSE 'RESTRICTIVE' END,
            CASE item.polcmd WHEN '*' THEN 'ALL' WHEN 'r' THEN 'SELECT' WHEN 'a' THEN 'INSERT' WHEN 'w' THEN 'UPDATE' WHEN 'd' THEN 'DELETE' END,
            (SELECT string_agg(CASE WHEN role_id = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(role_id)) END, ', ' ORDER BY role_id)
              FROM unnest(item.polroles) role_id),
            CASE WHEN item.polqual IS NOT NULL THEN ' USING (' || pg_get_expr(item.polqual, item.polrelid, false) || ')' ELSE '' END,
            CASE WHEN item.polwithcheck IS NOT NULL THEN ' WITH CHECK (' || pg_get_expr(item.polwithcheck, item.polrelid, false) || ')' ELSE '' END)
        ));
    END LOOP;

    IF target = 'users' THEN
      INSERT INTO web_backup_20261026.inventory VALUES (target, true, NULL, NULL, NULL, 'Metadata only; users rows are unchanged by migration and are deliberately excluded');
    ELSE
      backup_table := 'data_' || target;
      -- CTAS copies values, without installing source defaults, triggers or FKs.
      EXECUTE format('CREATE TABLE %I.%I AS SELECT * FROM public.%I', backup_schema, backup_table, target);
      EXECUTE format('SELECT count(*) FROM public.%I', target) INTO source_count;
      EXECUTE format('SELECT count(*) FROM %I.%I', backup_schema, backup_table) INTO copied_count;
      IF source_count <> copied_count THEN
        RAISE EXCEPTION 'Backup row-count mismatch for %; entire backup rolled back', target;
      END IF;
      INSERT INTO web_backup_20261026.inventory VALUES (target, true, backup_table, source_count, copied_count, 'Data and metadata copied at this transaction snapshot');
    END IF;
  END LOOP;

  -- Save the exact pre-existing overload replaced by the quota migration, if any.
  INSERT INTO web_backup_20261026.catalog_metadata
    SELECT 'function', 'public.consume_web_ai_quota(uuid,text,integer,integer,integer)',
      jsonb_build_object('existed', p.oid IS NOT NULL,
        'owner', pg_get_userbyid(p.proowner), 'kind', p.prokind,
        'definition', CASE WHEN p.prokind IN ('f','p','w') THEN pg_get_functiondef(p.oid) END,
        'acl_was_null', p.proacl IS NULL, 'raw_acl', p.proacl::text,
        'grants', (SELECT jsonb_agg(jsonb_build_object(
          'grantor', pg_get_userbyid(a.grantor),
          'grantee', CASE WHEN a.grantee = 0 THEN 'PUBLIC' ELSE pg_get_userbyid(a.grantee) END,
          'privilege', a.privilege_type, 'grantable', a.is_grantable
        ) ORDER BY a.grantee, a.privilege_type)
          FROM aclexplode(COALESCE(p.proacl, acldefault('f', p.proowner))) a))
    FROM (SELECT to_regprocedure('public.consume_web_ai_quota(uuid,text,integer,integer,integer)') AS oid) wanted
    LEFT JOIN pg_proc p ON p.oid = wanted.oid;

  FOR item IN
    SELECT seq.oid, n.nspname, seq.relname, seq.relowner, seq.relacl, to_jsonb(s) - 'seqrelid' AS settings,
      parent.relname AS owned_by_table, a.attname AS owned_by_column
    FROM pg_class parent JOIN pg_namespace pn ON pn.oid = parent.relnamespace AND pn.nspname = 'public'
    JOIN pg_depend d ON d.refobjid = parent.oid AND d.refclassid = 'pg_class'::regclass
      AND d.classid = 'pg_class'::regclass AND d.deptype IN ('a','i')
    JOIN pg_class seq ON seq.oid = d.objid AND seq.relkind = 'S'
    JOIN pg_namespace n ON n.oid = seq.relnamespace
    JOIN pg_sequence s ON s.seqrelid = seq.oid
    JOIN pg_attribute a ON a.attrelid = parent.oid AND a.attnum = d.refobjsubid
    WHERE parent.relname = ANY(targets)
    ORDER BY n.nspname, seq.relname
  LOOP
    EXECUTE format('SELECT jsonb_build_object(''last_value'',last_value,''is_called'',is_called) FROM %I.%I', item.nspname, item.relname) INTO sequence_state;
    INSERT INTO web_backup_20261026.catalog_metadata VALUES ('sequence', format('%I.%I', item.nspname, item.relname),
      jsonb_build_object('owner', pg_get_userbyid(item.relowner), 'raw_acl', item.relacl::text,
        'acl_was_null', item.relacl IS NULL, 'settings', item.settings, 'state', sequence_state,
        'owned_by_table', item.owned_by_table, 'owned_by_column', item.owned_by_column));
  END LOOP;

  -- New objects may inherit Supabase global default grants. Revoke ALL grantees
  -- other than postgres, including roles beyond anon/authenticated/service_role.
  -- All changes stay inside this new private schema and the same transaction.
  FOR item IN SELECT c.oid, c.relname FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
      WHERE n.nspname = backup_schema AND c.relkind IN ('r','p') LOOP
    EXECUTE format('ALTER TABLE %I.%I ENABLE ROW LEVEL SECURITY', backup_schema, item.relname);
    FOR privilege_record IN
      SELECT DISTINCT a.grantee FROM pg_class c
      CROSS JOIN LATERAL aclexplode(COALESCE(c.relacl, acldefault('r', c.relowner))) a
      WHERE c.oid = item.oid AND a.grantee <> administrator
    LOOP
      EXECUTE format('REVOKE ALL ON TABLE %I.%I FROM %s CASCADE', backup_schema, item.relname,
        CASE WHEN privilege_record.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(privilege_record.grantee)) END);
    END LOOP;
  END LOOP;
  INSERT INTO web_backup_20261026.manifest VALUES (
    backup_version, transaction_timestamp(), current_database(),
    pg_current_snapshot()::text, current_setting('server_version'), true
  );
END
$backup$;

-- Only aggregate verification leaves the private schema; no row contents or ACL
-- expressions are included in the result. users counts stay NULL by design.
SELECT jsonb_pretty(jsonb_build_object(
  'snapshot', (SELECT jsonb_build_object('version', version, 'created_at', created_at, 'completed', completed)
    FROM web_backup_20261026.manifest),
  'tables', (SELECT jsonb_agg(jsonb_build_object(
    'table', table_name, 'existed', existed, 'data_copied', data_table IS NOT NULL,
    'source_rows', source_rows, 'copied_rows', copied_rows,
    'rows_match', CASE WHEN data_table IS NOT NULL THEN source_rows = copied_rows END,
    'note', note
  ) ORDER BY table_name) FROM web_backup_20261026.inventory),
  'metadata_counts', (SELECT jsonb_object_agg(kind, entries)
    FROM (SELECT kind, count(*) AS entries FROM web_backup_20261026.catalog_metadata GROUP BY kind) totals),
  'scope', 'Private in-database snapshot; users data deliberately excluded; not external backup or PITR'
)) AS web_backup_verification;

COMMIT;
