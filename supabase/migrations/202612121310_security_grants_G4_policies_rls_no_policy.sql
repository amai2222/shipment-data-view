-- ============================================================================
-- 202612121310_security_grants_G4_policies_rls_no_policy.sql
-- G4：修复 "RLS=on 且 0 条策略" 的表 —— 登录用户（authenticated）此前读到 0 行（既有缺陷）。
--     对每张表建一条 FOR ALL TO authenticated USING (true) WITH CHECK (true) 策略。
-- 范围：只处理 2026-12-12 线上实测 RLS=on 且 0 策略的 23 张表中的 22 张；
--       第 23 张 auth_users_backup_20251103 由 G5 删除，不建策略。
--       已有策略的表不动；RLS=off 且 0 策略的表不动。
-- anon 对表没有任何权限（见 G2），本文件也不给 anon 放行。
-- 回滚：ubantu ~/zkzy-backups/rollback-grants-20261212.sql（DROP POLICY）
-- ============================================================================
BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
DECLARE
  t text;
  c regclass;
  tbls text[] := ARRAY[
    'dispatch_orders',
    'external_platforms',
    'fleet_manager_favorite_route_drivers',
    'fleet_manager_favorite_routes',
    'fleet_manager_projects',
    'frontend_error_logs',
    'function_backup_log',
    'internal_driver_expense_applications',
    'internal_driver_monthly_salary',
    'internal_driver_project_routes',
    'internal_driver_vehicle_relations',
    'internal_drivers',
    'internal_vehicle_certificates',
    'internal_vehicle_change_applications',
    'internal_vehicle_driver_history',
    'internal_vehicle_expense_details',
    'internal_vehicle_ledger',
    'internal_vehicle_monthly_income',
    'internal_vehicle_monthly_summary',
    'internal_vehicles',
    'invoice_receipt_records',
    'invoice_request_details'
  ];
BEGIN
  FOREACH t IN ARRAY tbls LOOP
    c := ('public.' || quote_ident(t))::regclass;
    IF NOT (SELECT relrowsecurity FROM pg_class WHERE oid = c) THEN
      RAISE EXCEPTION '表 % 的 RLS 不是开启状态，停止（不改动任何表）', t;
    END IF;
    IF EXISTS (SELECT 1 FROM pg_policy WHERE polrelid = c) THEN
      RAISE EXCEPTION '表 % 已存在策略，停止（不改动任何表）', t;
    END IF;
    EXECUTE format('CREATE POLICY %I ON %s FOR ALL TO authenticated USING (true) WITH CHECK (true)', t || '_authenticated_all', c);
  END LOOP;
END
$$;

COMMIT;

-- 核对：不应再有 RLS=on 且 0 策略的表（G5 删除备份表之前，auth_users_backup_20251103 仍会是 0 策略）
SELECT c.relname AS "RLS=on 且 0 策略"
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind IN ('r', 'p') AND c.relrowsecurity
  AND NOT EXISTS (SELECT 1 FROM pg_policy pol WHERE pol.polrelid = c.oid)
ORDER BY 1;

SELECT count(*) AS new_policies
FROM pg_policy WHERE polname LIKE '%\_authenticated\_all' AND polname <> 'auth_users_backup_20251103_authenticated_all';

NOTIFY pgrst, 'reload schema';
