-- ============================================================================
-- 202612121310_security_grants_G5_drop_backup_tables.sql
-- G5：删除三张可被匿名读取的备份表。删除前校验行数与 ~/zkzy-backups 下已有的导出一致
--     （auth_users_backup_20251103 = 5 行、role_permission_templates_backup_20251103 = 6 行、
--       user_permissions_backup_20251103 = 0 行；每张表都有 .sql 和 .dump 两个导出，权限 600）。
-- 回滚：ubantu ~/zkzy-backups/rollback-grants-20261212.sql
-- ============================================================================
BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
DECLARE n integer;
BEGIN
  IF to_regclass('public.auth_users_backup_20251103') IS NULL THEN RAISE EXCEPTION 'auth_users_backup_20251103 不存在'; END IF;
  IF to_regclass('public.role_permission_templates_backup_20251103') IS NULL THEN RAISE EXCEPTION 'role_permission_templates_backup_20251103 不存在'; END IF;
  IF to_regclass('public.user_permissions_backup_20251103') IS NULL THEN RAISE EXCEPTION 'user_permissions_backup_20251103 不存在'; END IF;

  EXECUTE 'SELECT count(*) FROM public.auth_users_backup_20251103' INTO n;
  IF n <> 5 THEN RAISE EXCEPTION 'auth_users_backup_20251103 行数 % 与导出（5）不一致，停止', n; END IF;
  EXECUTE 'SELECT count(*) FROM public.role_permission_templates_backup_20251103' INTO n;
  IF n <> 6 THEN RAISE EXCEPTION 'role_permission_templates_backup_20251103 行数 % 与导出（6）不一致，停止', n; END IF;
  EXECUTE 'SELECT count(*) FROM public.user_permissions_backup_20251103' INTO n;
  IF n <> 0 THEN RAISE EXCEPTION 'user_permissions_backup_20251103 行数 % 与导出（0）不一致，停止', n; END IF;
END
$$;

DROP TABLE public.auth_users_backup_20251103;
DROP TABLE public.role_permission_templates_backup_20251103;
DROP TABLE public.user_permissions_backup_20251103;

COMMIT;

-- 核对
SELECT to_regclass('public.auth_users_backup_20251103') AS auth_users_backup,
       to_regclass('public.role_permission_templates_backup_20251103') AS role_permission_templates_backup,
       to_regclass('public.user_permissions_backup_20251103') AS user_permissions_backup;

NOTIFY pgrst, 'reload schema';
