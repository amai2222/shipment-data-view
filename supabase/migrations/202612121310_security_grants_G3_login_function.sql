-- ============================================================================
-- 202612121310_security_grants_G3_login_function.sql
-- G3：登录查询函数 get_login_email_by_username(p_username text)
--     只返回 email 和 is_active 两列；SECURITY DEFINER + 固定 search_path；
--     仅 anon 和 authenticated 可执行。函数名与参数名不能改（前端登录流程按名调用）。
-- 回滚：DROP FUNCTION IF EXISTS public.get_login_email_by_username(text);
-- ============================================================================
BEGIN;
SET LOCAL lock_timeout = '5s';

CREATE OR REPLACE FUNCTION public.get_login_email_by_username(p_username text)
RETURNS TABLE (email text, is_active boolean)
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public
AS $$
  SELECT pr.email, pr.is_active
  FROM public.profiles pr
  WHERE pr.username = p_username
  LIMIT 1
$$;

REVOKE ALL PRIVILEGES ON FUNCTION public.get_login_email_by_username(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.get_login_email_by_username(text) TO anon, authenticated;

COMMIT;

-- 核对
SELECT p.proname, pg_get_function_identity_arguments(p.oid) AS args, p.prosecdef, p.provolatile, p.proconfig,
       p.proacl::text,
       has_function_privilege('anon', p.oid, 'EXECUTE') AS anon_exec,
       has_function_privilege('authenticated', p.oid, 'EXECUTE') AS authenticated_exec
FROM pg_proc p WHERE p.oid = 'public.get_login_email_by_username(text)'::regprocedure;

NOTIFY pgrst, 'reload schema';
