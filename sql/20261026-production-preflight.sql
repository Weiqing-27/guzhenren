-- Production preflight for the three 20261025 web migrations.
-- READ ONLY: no data, schema, grants, policies, or persistent settings are changed.
-- Run the complete script in Supabase SQL Editor as the database administrator.
-- Returns one JSON report containing schema metadata and aggregate counts only.
-- Missing tables/columns are reported instead of being referenced by static SQL.
-- query_to_xml executes only generated SELECT/count queries against fixed table names.
-- If the timeout is reached, the transaction aborts without changing the database.
BEGIN TRANSACTION READ ONLY;
SET LOCAL statement_timeout = '30s';
SET LOCAL lock_timeout = '3s';
SET LOCAL search_path = pg_catalog, pg_temp;

WITH
expected(table_name, migration_creates_table, owns_data, required_columns) AS (
  VALUES
    ('users', false, false, ARRAY['user_id','username','password_hash','avatar_url','role','created_at']),
    ('tasks', false, true, ARRAY['id','title','description','category','priority','progress','start_date','end_date','status','created_at','updated_at']),
    ('diaries', false, true, ARRAY['id','title','type','content','created_at','updated_at']),
    ('submissions', false, true, ARRAY['id','question_id','user_code','ai_result','status','created_at']),
    ('task_plans', false, true, ARRAY['id','task_id']),
    ('questions', false, false, ARRAY['id','title','content','type','difficulty','code_template','created_at']),
    ('ruankao_questions', false, false, ARRAY['id','subject','chapter','qtype','stem','options','answer','explanation','difficulty','tags','external_id','created_at','updated_at']),
    ('ruankao_attempts', false, true, ARRAY['id','user_id','question_id','user_answer','is_correct','created_at']),
    ('ruankao_wrong_book', false, true, ARRAY['id','user_id','question_id','wrong_count','last_wrong_at','mastered','created_at','updated_at']),
    ('ruankao_notes', false, true, ARRAY['id','user_id','title','content','category','created_at','updated_at']),
    ('ruankao_checkins', false, true, ARRAY['id','user_id','checkin_date','study_minutes','note','created_at','updated_at']),
    ('ruankao_knowledge', false, false, ARRAY['id','category','title','content','keywords','sort_order','external_id','created_at']),
    ('code_workspaces', true, true, ARRAY['id','user_id','title','category','html','css','js','revision','created_at','updated_at']),
    ('web_ai_usage', true, true, ARRAY['user_id','action','quota_date','daily_used','minute_start','minute_used'])
),
relations AS (
  SELECT e.*, c.oid, c.relkind, c.relrowsecurity, c.relforcerowsecurity,
    COALESCE(c.relkind IN ('r','p'), false) AS is_table
  FROM expected e
  LEFT JOIN pg_namespace n ON n.nspname = 'public'
  LEFT JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = e.table_name
),
columns AS (
  SELECT r.table_name, a.attname AS column_name, a.attnum, a.atttypid,
    t.typname AS internal_type, format_type(a.atttypid, a.atttypmod) AS data_type,
    a.attnotnull AS not_null, a.atthasdef AS has_default,
    a.attidentity AS identity_kind, a.attgenerated AS generated_kind
  FROM relations r
  JOIN pg_attribute a ON a.attrelid = r.oid AND a.attnum > 0 AND NOT a.attisdropped
  JOIN pg_type t ON t.oid = a.atttypid
),
table_status AS (
  SELECT r.*,
    ARRAY(SELECT name FROM unnest(r.required_columns) name
      WHERE NOT EXISTS (SELECT 1 FROM columns c WHERE c.table_name = r.table_name AND c.column_name = name)) AS missing_columns,
    EXISTS (SELECT 1 FROM columns c WHERE c.table_name = r.table_name AND c.column_name = 'user_id') AS has_user_id,
    EXISTS (SELECT 1 FROM columns c WHERE c.table_name = r.table_name AND c.column_name = 'id') AS has_id
  FROM relations r
),
role_status AS (
  SELECT requested.role_name, r.oid, r.rolbypassrls
  FROM unnest(ARRAY['anon','authenticated','service_role']) requested(role_name)
  LEFT JOIN pg_roles r ON r.rolname = requested.role_name
),
user_schema AS (
  SELECT
    COALESCE((SELECT is_table FROM table_status WHERE table_name = 'users'), false)
      AND EXISTS (SELECT 1 FROM columns WHERE table_name = 'users' AND column_name = 'user_id') AS has_users_id,
    COALESCE((SELECT is_table FROM table_status WHERE table_name = 'users'), false)
      AND EXISTS (SELECT 1 FROM columns WHERE table_name = 'users' AND column_name = 'user_id')
      AND EXISTS (SELECT 1 FROM columns WHERE table_name = 'users' AND column_name = 'username') AS can_check_account,
    EXISTS (
      SELECT 1 FROM pg_index i
      JOIN table_status r ON r.oid = i.indrelid AND r.table_name = 'users'
      JOIN columns c ON c.table_name = 'users' AND c.column_name = 'user_id'
      WHERE i.indisunique AND i.indisvalid AND i.indimmediate
        AND i.indnkeyatts = 1 AND i.indkey[0] = c.attnum
        AND i.indpred IS NULL AND i.indexprs IS NULL
    ) AS users_id_has_unique_key
),
-- CASE guards ensure nonexistent relations never enter an executed query.
count_documents AS MATERIALIZED (
  SELECT r.table_name,
    CASE WHEN r.is_table THEN query_to_xml(format(
      'SELECT count(*) AS total_rows, %s AS ownerless_rows, %s AS owners_without_users FROM public.%I r',
      CASE WHEN NOT r.owns_data THEN 'NULL::bigint'
        WHEN r.has_user_id THEN 'count(*) FILTER (WHERE r.user_id IS NULL)'
        ELSE 'count(*)' END,
      CASE WHEN r.owns_data AND r.has_user_id AND u.has_users_id
        THEN 'count(*) FILTER (WHERE r.user_id IS NOT NULL AND NOT EXISTS (SELECT 1 FROM public.users u WHERE u.user_id::text = r.user_id::text))'
        ELSE 'NULL::bigint' END,
      r.table_name), true, false, '') END AS document
  FROM table_status r CROSS JOIN user_schema u
),
row_counts AS (
  SELECT table_name,
    (xpath('/table/row/total_rows/text()', document))[1]::text::bigint AS total_rows,
    (xpath('/table/row/ownerless_rows/text()', document))[1]::text::bigint AS ownerless_rows,
    (xpath('/table/row/owners_without_users/text()', document))[1]::text::bigint AS owners_without_users
  FROM count_documents
),
account_document AS MATERIALIZED (
  SELECT CASE WHEN can_check_account THEN query_to_xml(
    'SELECT count(*) AS matching_accounts, count(user_id) AS accounts_with_id FROM public.users WHERE username = ''weiqing''',
    true, false, '') END AS document
  FROM user_schema
),
account_counts AS (
  SELECT (xpath('/table/row/matching_accounts/text()', document))[1]::text::bigint AS matching_accounts,
    (xpath('/table/row/accounts_with_id/text()', document))[1]::text::bigint AS accounts_with_id
  FROM account_document
),
plan_document AS MATERIALIZED (
  SELECT CASE WHEN p.is_table AND t.is_table AND t.has_id
      AND EXISTS (SELECT 1 FROM columns WHERE table_name = 'task_plans' AND column_name = 'task_id')
    THEN query_to_xml(format(
      'SELECT count(*) FILTER (WHERE t.id IS NULL) AS orphan_plans,
        count(*) FILTER (WHERE %1$s IS NULL AND t.id IS NULL) AS ownerless_orphan_plans,
        count(*) FILTER (WHERE %1$s IS NULL AND t.id IS NOT NULL AND (%2$s IS NULL OR %3$s)) AS eligible_ownerless_plans,
        count(*) FILTER (WHERE %1$s IS NULL AND t.id IS NOT NULL AND %2$s IS NOT NULL AND NOT (%3$s)) AS ownerless_plans_with_other_parent_owner,
        count(*) FILTER (WHERE %1$s IS NOT NULL AND t.id IS NOT NULL AND %2$s IS NOT NULL AND %1$s <> %2$s) AS existing_owner_mismatches
       FROM public.task_plans p LEFT JOIN public.tasks t ON p.task_id::text = t.id::text',
      CASE WHEN p.has_user_id THEN 'p.user_id::text' ELSE 'NULL::text' END,
      CASE WHEN t.has_user_id THEN 't.user_id::text' ELSE 'NULL::text' END,
      CASE WHEN t.has_user_id AND u.can_check_account
        THEN 'EXISTS (SELECT 1 FROM public.users u WHERE u.username = ''weiqing'' AND u.user_id::text = t.user_id::text)'
        ELSE 'false' END), true, false, '') END AS document
  FROM table_status p CROSS JOIN table_status t CROSS JOIN user_schema u
  WHERE p.table_name = 'task_plans' AND t.table_name = 'tasks'
),
plan_counts AS (
  SELECT (xpath('/table/row/orphan_plans/text()', document))[1]::text::bigint AS orphan_plans,
    (xpath('/table/row/ownerless_orphan_plans/text()', document))[1]::text::bigint AS ownerless_orphan_plans,
    (xpath('/table/row/eligible_ownerless_plans/text()', document))[1]::text::bigint AS eligible_ownerless_plans,
    (xpath('/table/row/ownerless_plans_with_other_parent_owner/text()', document))[1]::text::bigint AS ownerless_plans_with_other_parent_owner,
    (xpath('/table/row/existing_owner_mismatches/text()', document))[1]::text::bigint AS existing_owner_mismatches
  FROM plan_document
),
score_status AS (
  SELECT r.is_table, c.data_type,
    COALESCE(c.internal_type IN ('int2','int4','int8','numeric','float4','float8'), false) AS is_numeric
  FROM table_status r LEFT JOIN columns c ON c.table_name = r.table_name AND c.column_name = 'score'
  WHERE r.table_name = 'submissions'
),
score_document AS MATERIALIZED (
  SELECT CASE WHEN is_table AND is_numeric THEN query_to_xml(
    'SELECT count(*) FILTER (WHERE score IS NOT NULL) AS scored_rows,
      count(*) FILTER (WHERE score < 0 OR score > 10) AS out_of_range_rows
     FROM public.submissions', true, false, '') END AS document
  FROM score_status
),
sequences AS (
  SELECT table_name, CASE WHEN is_table AND has_id
    THEN pg_get_serial_sequence(format('%I.%I', 'public', table_name), 'id') END AS sequence_name
  FROM table_status
),
sequence_permissions AS (
  SELECT table_name, sequence_name,
    CASE WHEN sequence_name IS NOT NULL AND EXISTS (SELECT 1 FROM role_status WHERE role_name = 'service_role' AND oid IS NOT NULL)
      THEN has_sequence_privilege('service_role', sequence_name, 'USAGE') END AS service_role_usage,
    CASE WHEN sequence_name IS NOT NULL AND EXISTS (SELECT 1 FROM role_status WHERE role_name = 'service_role' AND oid IS NOT NULL)
      THEN has_sequence_privilege('service_role', sequence_name, 'UPDATE') END AS service_role_update,
    CASE WHEN sequence_name IS NOT NULL AND EXISTS (SELECT 1 FROM role_status WHERE role_name = 'service_role' AND oid IS NOT NULL)
      THEN has_sequence_privilege('service_role', sequence_name, 'USAGE')
        OR has_sequence_privilege('service_role', sequence_name, 'UPDATE') END AS service_role_can_nextval
  FROM sequences
),
schema_blockers AS (
  SELECT table_name, 'required_table_missing' AS issue FROM table_status WHERE NOT migration_creates_table AND oid IS NULL
  UNION ALL SELECT table_name, 'existing_relation_is_not_a_table' FROM table_status WHERE oid IS NOT NULL AND NOT is_table
  UNION ALL SELECT table_name, 'required_columns_missing: ' || array_to_string(missing_columns, ', ')
    FROM table_status WHERE is_table AND cardinality(missing_columns) > 0
  UNION ALL SELECT table_name, 'user_id_must_be_uuid: ' || data_type FROM columns
    WHERE column_name = 'user_id' AND internal_type <> 'uuid'
  UNION ALL SELECT 'users', 'user_id_requires_a_valid_nonpartial_unique_key'
    FROM user_schema WHERE has_users_id AND NOT users_id_has_unique_key
  UNION ALL SELECT 'submissions', 'existing_score_type_is_not_numeric: ' || data_type
    FROM score_status WHERE is_table AND data_type IS NOT NULL AND NOT is_numeric
),
access_state AS (
  SELECT t.table_name,
    CASE WHEN t.is_table AND anon.oid IS NOT NULL THEN has_table_privilege(anon.oid, t.oid, 'SELECT') END AS anon_table_select,
    CASE WHEN t.is_table AND anon.oid IS NOT NULL THEN has_table_privilege(anon.oid, t.oid, 'INSERT') END AS anon_table_insert,
    CASE WHEN t.is_table AND srv.oid IS NOT NULL THEN
      has_table_privilege(srv.oid, t.oid, 'SELECT')
      AND has_table_privilege(srv.oid, t.oid, 'INSERT')
      AND has_table_privilege(srv.oid, t.oid, 'UPDATE')
      AND has_table_privilege(srv.oid, t.oid, 'DELETE') END AS service_role_all_crud,
    CASE WHEN t.is_table AND anon.oid IS NOT NULL AND t.table_name = 'users'
      AND EXISTS (SELECT 1 FROM columns WHERE table_name = 'users' AND column_name = 'password_hash')
      THEN has_column_privilege(anon.oid, t.oid, 'password_hash', 'SELECT') END AS anon_can_read_password_hash
  FROM table_status t
  CROSS JOIN role_status anon CROSS JOIN role_status srv
  WHERE anon.role_name = 'anon' AND srv.role_name = 'service_role'
)
SELECT jsonb_pretty(jsonb_build_object(
  'report', '20261026-production-preflight',
  'read_only', true,
  'schema_blockers', COALESCE((SELECT jsonb_agg(to_jsonb(b) ORDER BY table_name, issue) FROM schema_blockers b), '[]'::jsonb),
  'tables', (SELECT jsonb_agg(jsonb_build_object(
    'table', r.table_name, 'exists', r.oid IS NOT NULL, 'is_table', r.is_table,
    'created_by_migration_if_missing', r.migration_creates_table,
    'rls_enabled', r.relrowsecurity, 'rls_forced', r.relforcerowsecurity,
    'missing_required_columns', r.missing_columns,
    'columns', COALESCE((SELECT jsonb_agg(jsonb_build_object(
      'name', c.column_name, 'type', c.data_type, 'not_null', c.not_null,
      'has_default', c.has_default, 'identity', c.identity_kind, 'generated', c.generated_kind
    ) ORDER BY c.attnum) FROM columns c WHERE c.table_name = r.table_name), '[]'::jsonb)
  ) ORDER BY r.table_name) FROM table_status r),
  'constraints', COALESCE((SELECT jsonb_agg(jsonb_build_object(
    'table', r.table_name, 'name', c.conname, 'type', c.contype,
    'validated', c.convalidated, 'definition', pg_get_constraintdef(c.oid)
  ) ORDER BY r.table_name, c.conname) FROM pg_constraint c JOIN table_status r ON r.oid = c.conrelid), '[]'::jsonb),
  'weiqing_account', (SELECT to_jsonb(a) || jsonb_build_object(
    'unique_nonnull_account', COALESCE(a.matching_accounts = 1 AND a.accounts_with_id = 1, false)
  ) FROM account_counts a),
  'row_counts', (SELECT jsonb_agg(to_jsonb(c) ORDER BY table_name) FROM row_counts c),
  'task_plan_counts', (SELECT to_jsonb(p) FROM plan_counts p),
  'submission_score', (SELECT jsonb_build_object(
    'column_type', s.data_type, 'is_numeric', s.is_numeric,
    'scored_rows', (xpath('/table/row/scored_rows/text()', d.document))[1]::text::bigint,
    'out_of_range_rows', (xpath('/table/row/out_of_range_rows/text()', d.document))[1]::text::bigint
  ) FROM score_status s CROSS JOIN score_document d),
  'sequence_permissions', (SELECT jsonb_agg(to_jsonb(s) ORDER BY table_name) FROM sequence_permissions s),
  'roles', (SELECT jsonb_agg(jsonb_build_object(
    'role', role_name, 'exists', oid IS NOT NULL, 'bypass_rls', rolbypassrls
  ) ORDER BY role_name) FROM role_status),
  'current_access', (SELECT jsonb_agg(to_jsonb(a) ORDER BY table_name) FROM access_state a),
  'policy_inventory', COALESCE((SELECT jsonb_agg(jsonb_build_object(
    'table', p.tablename, 'name', p.policyname, 'roles', p.roles, 'command', p.cmd, 'permissive', p.permissive
  ) ORDER BY p.tablename, p.policyname) FROM pg_policies p
    WHERE p.schemaname = 'public' AND p.tablename IN (SELECT table_name FROM expected)), '[]'::jsonb),
  'interpretation', jsonb_build_array(
    'Resolve schema_blockers and require exactly one nonnull weiqing account before applying owner allocation.',
    'Missing code_workspaces/web_ai_usage tables are expected before the first migration; an existing incomplete table is not upgraded by CREATE TABLE IF NOT EXISTS.',
    'Ownerless counts treat a missing user_id column as all existing rows being ownerless; null counts mean the relevant query was unavailable or not applicable.',
    'Eligible plan counts assume the unique weiqing account check passed; orphan plans and plans linked to another account remain unallocated.',
    'Nonzero out_of_range_rows can make the owner UPDATE fail after the new score CHECK is installed.',
    'Review existing foreign keys to auth.users/custom_user; adding a users foreign key does not remove the old one.',
    'A false service_role_can_nextval means neither USAGE nor UPDATE is available on the sequence, blocking serial inserts even after table grants; service_role must bypass RLS.',
    'Access is the current state before migration; anon_can_read_password_hash=true indicates the exposure the migration closes.',
    'This file does not back up data or policy definitions and does not execute any migration.'
  )
)) AS production_preflight_report;

COMMIT;
