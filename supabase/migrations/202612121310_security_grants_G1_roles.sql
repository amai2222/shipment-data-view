-- ============================================================================
-- 202612121310_security_grants_G1_roles.sql
-- G1：确认角色存在；anon / authenticated / service_role 授予 authenticator 成员关系；
--     authenticator 对 schema public 有 USAGE。
-- 不改变 authenticated / service_role 的任何表、序列、函数权限。
-- ============================================================================
BEGIN;
SET LOCAL lock_timeout = '5s';

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'anon') THEN
    CREATE ROLE anon NOLOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticated') THEN
    CREATE ROLE authenticated NOLOGIN NOINHERIT;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
    CREATE ROLE service_role NOLOGIN NOINHERIT BYPASSRLS;
  END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'authenticator') THEN
    CREATE ROLE authenticator LOGIN NOINHERIT;
  END IF;
END
$$;

ALTER ROLE anon NOLOGIN;
ALTER ROLE authenticated NOLOGIN;
ALTER ROLE service_role NOLOGIN;
ALTER ROLE authenticator NOINHERIT;

GRANT anon, authenticated, service_role TO authenticator;
GRANT USAGE ON SCHEMA public TO authenticator;

COMMIT;

-- 核对
SELECT r.rolname, r.rolcanlogin, r.rolinherit, r.rolbypassrls,
       pg_has_role('authenticator', r.rolname, 'MEMBER') AS authenticator_is_member,
       has_schema_privilege(r.rolname, 'public', 'USAGE') AS public_usage
FROM pg_roles r
WHERE r.rolname IN ('anon', 'authenticated', 'service_role', 'authenticator')
ORDER BY 1;
