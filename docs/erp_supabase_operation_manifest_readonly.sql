/*
  Storebase Supabase current operation manifest — READ ONLY

  Returns names, configuration metadata, and hashes only.
  It never returns Vault secret values, cron command text, or URL text.
*/

-- 01. Installed extensions. Do not pin extension versions in future CREATE
-- statements; compare installed/default compatibility separately.
SELECT
  e.extname AS extension_name,
  n.nspname AS installed_schema,
  e.extversion AS installed_version
FROM pg_extension e
JOIN pg_namespace n ON n.oid = e.extnamespace
ORDER BY e.extname;

-- 02. Current cron contract. New branches must install jobs inactive first.
SELECT
  jobid,
  jobname,
  schedule,
  active,
  database,
  username,
  md5(command) AS command_hash,
  command ~*
    '\m(select|call)\s+([a-zA-Z_][a-zA-Z0-9_]*\.)?[a-zA-Z_][a-zA-Z0-9_]*\s*\('
    AS routine_call_signal,
  command ~* '(http|net\.|vault\.)' AS external_or_secret_signal,
  jobname ~*
    '(journal|closing|depreciation|amortization|erp-recon|cash-location-drift)'
    AS erp_finance_signal
FROM cron.job
ORDER BY jobid;

-- 03. Storage bucket configuration; no object rows are returned.
SELECT
  id,
  name,
  owner_id IS NOT NULL AS has_owner,
  public,
  file_size_limit,
  allowed_mime_types,
  avif_autodetection
FROM storage.buckets
ORDER BY id;

-- 04. Storage policy contract by hash. Empty WITH CHECK on UPDATE requires
-- explicit security review before copying into a new baseline.
SELECT
  policyname,
  tablename,
  cmd,
  roles,
  md5(coalesce(qual, '')) AS qual_hash,
  md5(coalesce(with_check, '')) AS with_check_hash,
  cmd = 'UPDATE' AND with_check IS NULL AS update_missing_with_check
FROM pg_policies
WHERE schemaname = 'storage'
  AND tablename IN ('objects', 'buckets')
ORDER BY tablename, policyname;

-- 05. Vault contract: names and metadata only. Never select secret or
-- decrypted_secret in an audit artifact.
SELECT
  name,
  description IS NOT NULL AS has_description,
  created_at,
  updated_at
FROM vault.secrets
ORDER BY name;

-- 06. Application-owned outbound routine surface. Extension-owned functions
-- are excluded through pg_depend.
WITH app_routines AS (
  SELECT
    p.oid,
    n.nspname AS routine_schema,
    p.proname AS routine_name,
    pg_get_function_identity_arguments(p.oid) AS identity_arguments,
    lower(pg_get_functiondef(p.oid)) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind IN ('f', 'p')
    AND n.nspname IN ('public', 'private')
    AND NOT EXISTS (
      SELECT 1
      FROM pg_depend d
      WHERE d.classid = 'pg_proc'::regclass
        AND d.objid = p.oid
        AND d.refclassid = 'pg_extension'::regclass
        AND d.deptype = 'e'
    )
)
SELECT
  routine_schema,
  routine_name,
  identity_arguments,
  md5(definition) AS definition_hash,
  definition LIKE '%net.http_%' AS pg_net_signal,
  definition LIKE '%extensions.http_%' AS http_extension_signal,
  definition LIKE '%vault.%' AS vault_signal,
  md5(
    coalesce(
      (regexp_match(
        definition,
        'https?://([^/''"[:space:]]+)'
      ))[1],
      ''
    )
  ) AS first_host_hash
FROM app_routines
WHERE definition LIKE '%net.http_%'
   OR definition LIKE '%extensions.http_%'
   OR definition LIKE '%vault.%'
ORDER BY routine_schema, routine_name, identity_arguments;

-- 07. Summary gate.
WITH app_outbound AS (
  SELECT p.oid, lower(pg_get_functiondef(p.oid)) AS definition
  FROM pg_proc p
  JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE p.prokind IN ('f', 'p')
    AND n.nspname IN ('public', 'private')
    AND NOT EXISTS (
      SELECT 1
      FROM pg_depend d
      WHERE d.classid = 'pg_proc'::regclass
        AND d.objid = p.oid
        AND d.refclassid = 'pg_extension'::regclass
        AND d.deptype = 'e'
    )
),
counts AS (
  SELECT
    (SELECT count(*) FROM pg_extension) AS installed_extensions,
    (SELECT count(*) FROM cron.job) AS cron_jobs,
    (SELECT count(*) FROM cron.job WHERE active) AS active_cron_jobs,
    (SELECT count(*) FROM storage.buckets) AS storage_buckets,
    (
      SELECT count(*)
      FROM pg_policies
      WHERE schemaname = 'storage'
        AND tablename IN ('objects', 'buckets')
    ) AS storage_policies,
    (
      SELECT count(*)
      FROM pg_policies
      WHERE schemaname = 'storage'
        AND tablename IN ('objects', 'buckets')
        AND cmd = 'UPDATE'
        AND with_check IS NULL
    ) AS storage_update_missing_with_check,
    (SELECT count(*) FROM vault.secrets) AS vault_secret_names,
    (
      SELECT count(*)
      FROM app_outbound
      WHERE definition LIKE '%net.http_%'
         OR definition LIKE '%extensions.http_%'
         OR definition LIKE '%vault.%'
    ) AS app_outbound_routines,
    (
      SELECT count(*)
      FROM app_outbound
      WHERE definition LIKE '%vault.%'
    ) AS app_vault_routines
)
SELECT * FROM counts;
