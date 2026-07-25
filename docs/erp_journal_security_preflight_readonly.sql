/*
  ERP journal security and privilege preflight — READ ONLY

  Every executable statement in this file is SELECT or WITH ... SELECT.
  It returns metadata, booleans, counts, and hashes only.
  It must never return function bodies, credentials, secret values, JWTs,
  policy expressions, business rows, or maintenance evidence payloads.
*/

-- 01. Effective schema privileges for named application roles.
WITH roles(role_name) AS (
  VALUES ('anon'), ('authenticated'), ('service_role')
),
schemas(schema_name) AS (
  VALUES ('public'), ('private'), ('maintenance'), ('extensions'), ('vault')
)
SELECT
  r.role_name,
  s.schema_name,
  has_schema_privilege(r.role_name, s.schema_name, 'USAGE') AS can_use,
  has_schema_privilege(r.role_name, s.schema_name, 'CREATE') AS can_create
FROM roles r
CROSS JOIN schemas s
ORDER BY s.schema_name, r.role_name;

-- 02. Direct schema ACL, including PUBLIC (grantee OID 0).
SELECT
  n.nspname AS schema_name,
  CASE
    WHEN a.grantee = 0 THEN 'PUBLIC'
    ELSE pg_get_userbyid(a.grantee)
  END AS grantee,
  a.privilege_type,
  a.is_grantable
FROM pg_namespace n
CROSS JOIN LATERAL aclexplode(
  coalesce(n.nspacl, acldefault('n', n.nspowner))
) a
WHERE n.nspname IN (
  'public',
  'private',
  'maintenance',
  'extensions',
  'vault'
)
  AND (
    a.grantee = 0
    OR pg_get_userbyid(a.grantee) IN (
      'anon',
      'authenticated',
      'service_role'
    )
  )
ORDER BY n.nspname, grantee, a.privilege_type;

-- 03. RLS and policy command coverage. Expressions are intentionally omitted.
WITH scoped_tables(schema_name, table_name) AS (
  VALUES
    ('public', 'journal_entries'),
    ('public', 'journal_lines'),
    ('public', 'fiscal_years'),
    ('public', 'fiscal_periods'),
    ('public', 'journal_change_log'),
    ('public', 'integrity_check_registry'),
    ('public', 'store_opening_staging'),
    ('public', 'spatial_ref_sys'),
    ('maintenance', 'asset'),
    ('maintenance', 'usage_snapshot'),
    ('maintenance', 'dependency_edge'),
    ('maintenance', 'app_rpc_usage')
)
SELECT
  s.schema_name,
  s.table_name,
  c.relrowsecurity AS rls_enabled,
  c.relforcerowsecurity AS force_rls,
  p.policyname,
  p.roles,
  p.cmd AS policy_command,
  p.permissive
FROM scoped_tables s
LEFT JOIN pg_namespace n
  ON n.nspname = s.schema_name
LEFT JOIN pg_class c
  ON c.relnamespace = n.oid
 AND c.relname = s.table_name
 AND c.relkind IN ('r', 'p')
LEFT JOIN pg_policies p
  ON p.schemaname = s.schema_name
 AND p.tablename = s.table_name
ORDER BY s.schema_name, s.table_name, p.policyname;

-- 04. Effective table privilege matrix for named application roles.
WITH roles(role_name) AS (
  VALUES ('anon'), ('authenticated'), ('service_role')
),
scoped_tables(schema_name, table_name) AS (
  VALUES
    ('public', 'journal_entries'),
    ('public', 'journal_lines'),
    ('public', 'fiscal_years'),
    ('public', 'fiscal_periods'),
    ('public', 'journal_change_log'),
    ('public', 'integrity_check_registry'),
    ('public', 'store_opening_staging'),
    ('public', 'spatial_ref_sys'),
    ('maintenance', 'asset'),
    ('maintenance', 'usage_snapshot'),
    ('maintenance', 'dependency_edge'),
    ('maintenance', 'app_rpc_usage')
)
SELECT
  r.role_name,
  t.schema_name,
  t.table_name,
  has_table_privilege(
    r.role_name,
    format('%I.%I', t.schema_name, t.table_name),
    'SELECT'
  ) AS can_select,
  has_table_privilege(
    r.role_name,
    format('%I.%I', t.schema_name, t.table_name),
    'INSERT'
  ) AS can_insert,
  has_table_privilege(
    r.role_name,
    format('%I.%I', t.schema_name, t.table_name),
    'UPDATE'
  ) AS can_update,
  has_table_privilege(
    r.role_name,
    format('%I.%I', t.schema_name, t.table_name),
    'DELETE'
  ) AS can_delete,
  has_table_privilege(
    r.role_name,
    format('%I.%I', t.schema_name, t.table_name),
    'TRUNCATE'
  ) AS can_truncate
FROM roles r
CROSS JOIN scoped_tables t
WHERE to_regclass(format('%I.%I', t.schema_name, t.table_name)) IS NOT NULL
ORDER BY t.schema_name, t.table_name, r.role_name;

-- 05. Role attributes that change the meaning of RLS and grants.
SELECT
  rolname,
  rolsuper,
  rolinherit,
  rolcreaterole,
  rolcreatedb,
  rolcanlogin,
  rolreplication,
  rolbypassrls
FROM pg_roles
WHERE rolname IN ('anon', 'authenticated', 'service_role')
ORDER BY rolname;

-- 06. Relevant routine inventory without exposing function source.
WITH routines AS (
  SELECT
    p.oid,
    n.nspname,
    p.proname,
    p.proowner,
    p.prosecdef,
    p.prokind,
    p.proconfig,
    p.proacl,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    pg_get_functiondef(p.oid) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private', 'maintenance')
    AND p.prokind IN ('f', 'p')
),
matched AS (
  SELECT *
  FROM routines
  WHERE proname ~* (
    'journal|fiscal|period|opening|closing|deferred|amortization|'
    'inventory_create_invoice|withdrawal|notification'
  )
     OR definition ~* (
       'journal_entries|journal_lines|_journal_write_core|'
       'insert_journal_with_everything_utc'
     )
)
SELECT
  nspname AS schema_name,
  proname AS routine_name,
  identity_arguments,
  pg_get_userbyid(proowner) AS owner_name,
  prosecdef AS security_definer,
  prokind AS routine_kind,
  proconfig AS function_config,
  md5(definition) AS definition_hash,
  definition ~* '\mauth[.]uid[[:space:]]*[(]' AS checks_auth_uid,
  definition ~* 'verify_company_access' AS checks_company_access,
  definition ~* 'service_role|system[_ ]?role' AS checks_service_or_system,
  definition ~* '\mexecute[[:space:]]+' AS has_dynamic_execute_signal
FROM matched
ORDER BY nspname, proname, identity_arguments;

-- 07. Relevant routine ACL, including implicit/default PUBLIC EXECUTE.
WITH routines AS (
  SELECT
    p.oid,
    n.nspname,
    p.proname,
    p.proowner,
    p.proacl,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    pg_get_functiondef(p.oid) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private', 'maintenance')
    AND p.prokind IN ('f', 'p')
),
matched AS (
  SELECT *
  FROM routines
  WHERE proname ~* (
    'journal|fiscal|period|opening|closing|deferred|amortization|'
    'inventory_create_invoice|withdrawal|notification'
  )
     OR definition ~* (
       'journal_entries|journal_lines|_journal_write_core|'
       'insert_journal_with_everything_utc'
     )
)
SELECT
  r.nspname AS schema_name,
  r.proname AS routine_name,
  r.identity_arguments,
  CASE
    WHEN a.grantee = 0 THEN 'PUBLIC'
    ELSE pg_get_userbyid(a.grantee)
  END AS grantee,
  a.privilege_type,
  a.is_grantable
FROM matched r
CROSS JOIN LATERAL aclexplode(
  coalesce(r.proacl, acldefault('f', r.proowner))
) a
WHERE a.privilege_type = 'EXECUTE'
  AND (
    a.grantee = 0
    OR pg_get_userbyid(a.grantee) IN (
      'anon',
      'authenticated',
      'service_role'
    )
  )
ORDER BY r.nspname, r.proname, r.identity_arguments, grantee;

-- 08. SECURITY DEFINER search-path risk summary.
WITH definer_routines AS (
  SELECT
    p.oid,
    n.nspname,
    p.proname,
    p.proconfig,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    pg_get_functiondef(p.oid) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private', 'maintenance')
    AND p.prokind IN ('f', 'p')
    AND p.prosecdef
),
scoped AS (
  SELECT *
  FROM definer_routines
  WHERE proname ~* (
    'journal|fiscal|period|opening|closing|deferred|amortization|'
    'inventory_create_invoice|withdrawal|notification'
  )
     OR definition ~* (
       'journal_entries|journal_lines|_journal_write_core|'
       'insert_journal_with_everything_utc'
     )
),
classified AS (
  SELECT
    *,
    coalesce(
      (
        SELECT setting
        FROM unnest(coalesce(proconfig, ARRAY[]::text[])) setting
        WHERE setting ~* '^search_path='
        LIMIT 1
      ),
      ''
    ) AS search_path_setting
  FROM scoped
)
SELECT
  nspname AS schema_name,
  proname AS routine_name,
  identity_arguments,
  CASE
    WHEN search_path_setting = '' THEN 'missing'
    WHEN search_path_setting ~* '(^|[=,[:space:]])public([,[:space:]]|$)'
      OR search_path_setting ~* 'pg_temp'
      OR search_path_setting ~* '[$]user'
      THEN 'review_writable_path'
    ELSE 'fixed_trusted_path_candidate'
  END AS search_path_class,
  search_path_setting,
  md5(definition) AS definition_hash
FROM classified
ORDER BY search_path_class, nspname, proname, identity_arguments;

-- 09. Public/anonymous executable routines that can reach journal writes.
WITH journal_routines AS (
  SELECT
    p.oid,
    n.nspname,
    p.proname,
    p.proowner,
    p.proacl,
    p.prosecdef,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    pg_get_functiondef(p.oid) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private')
    AND p.prokind IN ('f', 'p')
    AND (
      p.proname ~* (
        'journal|opening|closing|deferred|amortization|'
        'inventory_create_invoice|withdrawal'
      )
      OR pg_get_functiondef(p.oid) ~* (
        'journal_entries|journal_lines|_journal_write_core|'
        'insert_journal_with_everything_utc'
      )
    )
),
effective_acl AS (
  SELECT
    r.*,
    bool_or(
      a.privilege_type = 'EXECUTE'
      AND a.grantee = 0
    ) AS public_execute,
    bool_or(
      a.privilege_type = 'EXECUTE'
      AND pg_get_userbyid(a.grantee) = 'anon'
    ) AS direct_anon_execute
  FROM journal_routines r
  CROSS JOIN LATERAL aclexplode(
    coalesce(r.proacl, acldefault('f', r.proowner))
  ) a
  GROUP BY
    r.oid,
    r.nspname,
    r.proname,
    r.proowner,
    r.proacl,
    r.prosecdef,
    r.identity_arguments,
    r.definition
)
SELECT
  nspname AS schema_name,
  proname AS routine_name,
  identity_arguments,
  prosecdef AS security_definer,
  public_execute,
  direct_anon_execute,
  md5(definition) AS definition_hash
FROM effective_acl
WHERE public_execute OR direct_anon_execute
ORDER BY nspname, proname, identity_arguments;

-- 10. Canonical writer, system adapter, cancellation, and core exact ACL.
WITH target_names(routine_name) AS (
  VALUES
    ('insert_journal_with_everything_utc'),
    ('insert_journal_system'),
    ('cancel_journal_with_everything_utc'),
    ('_journal_write_core'),
    ('store_commit_opening_ledger'),
    ('run_year_end_closing_cron'),
    ('run_owner_withdrawal_closing')
),
targets AS (
  SELECT
    p.oid,
    n.nspname,
    p.proname,
    p.proowner,
    p.proacl,
    p.prosecdef,
    p.proconfig,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    pg_get_functiondef(p.oid) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  JOIN target_names t ON t.routine_name = p.proname
  WHERE n.nspname IN ('public', 'private')
    AND p.prokind IN ('f', 'p')
)
SELECT
  t.nspname AS schema_name,
  t.proname AS routine_name,
  t.identity_arguments,
  pg_get_userbyid(t.proowner) AS owner_name,
  t.prosecdef AS security_definer,
  t.proconfig AS function_config,
  CASE
    WHEN a.grantee = 0 THEN 'PUBLIC'
    ELSE pg_get_userbyid(a.grantee)
  END AS grantee,
  a.privilege_type,
  md5(t.definition) AS definition_hash
FROM targets t
CROSS JOIN LATERAL aclexplode(
  coalesce(t.proacl, acldefault('f', t.proowner))
) a
WHERE a.privilege_type = 'EXECUTE'
ORDER BY t.nspname, t.proname, t.identity_arguments, grantee;

-- 11. Default privileges that can recreate future exposure.
SELECT
  pg_get_userbyid(d.defaclrole) AS owner_name,
  coalesce(n.nspname, '<all schemas>') AS schema_name,
  CASE d.defaclobjtype
    WHEN 'r' THEN 'table'
    WHEN 'S' THEN 'sequence'
    WHEN 'f' THEN 'function'
    WHEN 'T' THEN 'type'
    WHEN 'n' THEN 'schema'
    ELSE d.defaclobjtype::text
  END AS object_type,
  CASE
    WHEN a.grantee = 0 THEN 'PUBLIC'
    ELSE pg_get_userbyid(a.grantee)
  END AS grantee,
  a.privilege_type,
  a.is_grantable
FROM pg_default_acl d
LEFT JOIN pg_namespace n ON n.oid = d.defaclnamespace
CROSS JOIN LATERAL aclexplode(d.defaclacl) a
WHERE pg_get_userbyid(d.defaclrole) IN ('postgres', 'supabase_admin')
  AND (
    n.nspname = 'public'
    OR n.nspname IS NULL
  )
  AND (
    a.grantee = 0
    OR pg_get_userbyid(a.grantee) IN (
      'anon',
      'authenticated',
      'service_role'
    )
  )
ORDER BY owner_name, schema_name, object_type, grantee, a.privilege_type;

-- 12. Credential-literal detector. Never return the matching literal or source.
WITH routines AS (
  SELECT
    p.oid,
    n.nspname,
    p.proname,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    pg_get_functiondef(p.oid) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private', 'maintenance')
    AND p.prokind IN ('f', 'p')
)
SELECT
  nspname AS schema_name,
  proname AS routine_name,
  identity_arguments,
  definition ~* 'authorization' AS has_authorization_keyword,
  definition ~* 'bearer' AS has_bearer_keyword,
  definition ~* (
    '[A-Za-z0-9_-]{8,}[.][A-Za-z0-9_-]{8,}'
    '[.][A-Za-z0-9_-]{8,}'
  ) AS has_jwt_literal_signal,
  md5(definition) AS definition_hash
FROM routines
WHERE (
    definition ~* 'authorization'
    OR definition ~* 'bearer'
  )
  AND definition ~* (
    '[A-Za-z0-9_-]{8,}[.][A-Za-z0-9_-]{8,}'
    '[.][A-Za-z0-9_-]{8,}'
  )
ORDER BY nspname, proname, identity_arguments;

-- 13. Security gate summary. Expected target is zero for each risk count.
WITH routines AS (
  SELECT
    p.oid,
    n.nspname,
    p.proname,
    p.proowner,
    p.proacl,
    p.prosecdef,
    p.proconfig,
    pg_get_functiondef(p.oid) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname IN ('public', 'private')
    AND p.prokind IN ('f', 'p')
),
journal_routines AS (
  SELECT *
  FROM routines
  WHERE proname ~* (
    'journal|opening|closing|deferred|amortization|'
    'inventory_create_invoice|withdrawal'
  )
     OR definition ~* (
       'journal_entries|journal_lines|_journal_write_core|'
       'insert_journal_with_everything_utc'
     )
),
acl_flags AS (
  SELECT
    r.oid,
    bool_or(a.grantee = 0 AND a.privilege_type = 'EXECUTE')
      AS public_execute,
    bool_or(
      pg_get_userbyid(a.grantee) = 'anon'
      AND a.privilege_type = 'EXECUTE'
    ) AS anon_execute
  FROM journal_routines r
  CROSS JOIN LATERAL aclexplode(
    coalesce(r.proacl, acldefault('f', r.proowner))
  ) a
  GROUP BY r.oid
),
classified AS (
  SELECT
    r.*,
    coalesce(
      (
        SELECT setting
        FROM unnest(coalesce(r.proconfig, ARRAY[]::text[])) setting
        WHERE setting ~* '^search_path='
        LIMIT 1
      ),
      ''
    ) AS search_path_setting
  FROM journal_routines r
)
SELECT
  count(*) AS journal_routine_count,
  count(*) FILTER (
    WHERE c.nspname = 'public'
      AND (a.public_execute OR a.anon_execute)
  ) AS public_or_anon_executable_count,
  count(*) FILTER (
    WHERE c.prosecdef
      AND (
        c.search_path_setting = ''
        OR c.search_path_setting ~* (
          '(^|[=,[:space:]])public([,[:space:]]|$)|pg_temp|[$]user'
        )
      )
  ) AS unsafe_or_missing_definer_path_count,
  (
    SELECT count(*)
    FROM routines r
    WHERE (
        r.definition ~* 'authorization'
        OR r.definition ~* 'bearer'
      )
      AND r.definition ~* (
        '[A-Za-z0-9_-]{8,}[.][A-Za-z0-9_-]{8,}'
        '[.][A-Za-z0-9_-]{8,}'
      )
  ) AS credential_literal_signal_count
FROM classified c
JOIN acl_flags a ON a.oid = c.oid;
