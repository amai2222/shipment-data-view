-- ============================================================================
-- 202612121310_security_grants_G2_revoke_anon.sql
-- G2：撤销 anon 在 public schema 下的全部权限（表、视图、序列、函数），并修改默认权限，
--     以后 postgres 在 public 下新建的表/序列/函数不再自动授权给 anon / PUBLIC。
-- 例外：只有 G3 的 get_login_email_by_username(text) 对 anon 放行（由 G3 单独 GRANT，
--       本文件重复执行时也会跳过它）。不放行任何表。
-- 不改变 authenticated / service_role 的任何权限。
-- 回滚：ubantu ~/zkzy-backups/rollback-grants-20261212.sql
-- ============================================================================
BEGIN;
SET LOCAL lock_timeout = '5s';

-- 1. 默认权限：先改，保证此后新建的对象不会再带上 anon / PUBLIC
DO $$
DECLARE g record;
BEGIN
  FOR g IN SELECT DISTINCT defaclrole FROM pg_default_acl WHERE defaclnamespace = 'public'::regnamespace
  LOOP
    EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA public REVOKE ALL PRIVILEGES ON TABLES    FROM PUBLIC, anon', pg_get_userbyid(g.defaclrole));
    EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA public REVOKE ALL PRIVILEGES ON SEQUENCES FROM PUBLIC, anon', pg_get_userbyid(g.defaclrole));
    EXECUTE format('ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA public REVOKE ALL PRIVILEGES ON FUNCTIONS FROM PUBLIC, anon', pg_get_userbyid(g.defaclrole));
  END LOOP;
  -- 当前没有任何默认权限项的角色（当前执行角色 postgres）也补上
  IF NOT EXISTS (SELECT 1 FROM pg_default_acl WHERE defaclrole = (SELECT oid FROM pg_roles WHERE rolname = 'postgres') AND defaclnamespace = 'public'::regnamespace AND defaclobjtype = 'r') THEN
    ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL PRIVILEGES ON TABLES FROM PUBLIC, anon;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_default_acl WHERE defaclrole = (SELECT oid FROM pg_roles WHERE rolname = 'postgres') AND defaclnamespace = 'public'::regnamespace AND defaclobjtype = 'S') THEN
    ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL PRIVILEGES ON SEQUENCES FROM PUBLIC, anon;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_default_acl WHERE defaclrole = (SELECT oid FROM pg_roles WHERE rolname = 'postgres') AND defaclnamespace = 'public'::regnamespace AND defaclobjtype = 'f') THEN
    ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public REVOKE ALL PRIVILEGES ON FUNCTIONS FROM PUBLIC, anon;
  END IF;
END
$$;

-- 2. 现有表和视图
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT c.oid FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relkind IN ('r', 'v', 'm', 'p')
    ORDER BY c.relname
  LOOP
    EXECUTE format('REVOKE ALL PRIVILEGES ON TABLE %s FROM anon, PUBLIC', r.oid::regclass);
  END LOOP;
END
$$;

-- 3. 现有序列
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT c.oid FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE n.nspname = 'public' AND c.relkind = 'S'
    ORDER BY c.relname
  LOOP
    EXECUTE format('REVOKE ALL PRIVILEGES ON SEQUENCE %s FROM anon, PUBLIC', r.oid::regclass);
  END LOOP;
END
$$;

-- 4. 现有函数（跳过 get_login_email_by_username，它由 G3 授权给 anon）
DO $$
DECLARE r record;
BEGIN
  FOR r IN
    SELECT p.oid, p.proname FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public' AND p.proname <> 'get_login_email_by_username'
    ORDER BY p.proname
  LOOP
    EXECUTE format('REVOKE ALL PRIVILEGES ON FUNCTION %s FROM anon, PUBLIC', r.oid::regprocedure);
  END LOOP;
END
$$;

COMMIT;

-- 核对：anon 在 public 下不应再有任何表/序列权限；函数只允许 get_login_email_by_username
-- （用 ACL 展开判断，把 anon 的直接授权和 PUBLIC 的授权都算上）
SELECT 'anon_table_privs' AS check, count(*) AS n
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind IN ('r', 'v', 'm', 'p')
  AND EXISTS (SELECT 1 FROM aclexplode(COALESCE(c.relacl, acldefault(c.relkind, c.relowner))) a
              WHERE (a.grantee = 0 OR a.grantee = 'anon'::regrole))
UNION ALL
SELECT 'anon_sequence_privs', count(*)
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind = 'S'
  AND EXISTS (SELECT 1 FROM aclexplode(COALESCE(c.relacl, acldefault(c.relkind, c.relowner))) a
              WHERE (a.grantee = 0 OR a.grantee = 'anon'::regrole))
UNION ALL
SELECT 'anon_function_exec', count(*)
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public' AND has_function_privilege('anon', p.oid, 'EXECUTE')
UNION ALL
SELECT 'public_table_privs', count(*)
FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public' AND c.relkind IN ('r', 'v', 'm', 'p')
  AND EXISTS (SELECT 1 FROM aclexplode(COALESCE(c.relacl, acldefault(c.relkind, c.relowner))) a WHERE a.grantee = 0);

SELECT 'functions_without_authenticated_exec' AS check, count(*) AS n
FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public' AND NOT has_function_privilege('authenticated', p.oid, 'EXECUTE');

SELECT pg_get_userbyid(defaclrole) AS grantor, defaclobjtype, defaclacl::text
FROM pg_default_acl WHERE defaclnamespace = 'public'::regnamespace ORDER BY 1, 2;

NOTIFY pgrst, 'reload schema';
