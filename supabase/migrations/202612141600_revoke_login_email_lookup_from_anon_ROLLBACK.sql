-- ============================================================================
-- 202612141600_revoke_login_email_lookup_from_anon_ROLLBACK.sql
--
-- 回滚 202612141600：把 anon 对 get_login_email_by_username 的执行权还回去。
--
-- ⚠ 回滚即恢复「用户名 -> 邮箱」匿名枚举面：
--   任何人不登录、只带 anon key，就能逐个试用户名拿到邮箱与启用状态。
--   仅在 username-login Edge Function 不可用、需要临时让旧前端恢复登录时使用，
--   用完立即重新执行 202612141600 正向迁移。
-- ============================================================================

BEGIN;
SET LOCAL lock_timeout = '5s';

GRANT EXECUTE ON FUNCTION public.get_login_email_by_username(text) TO anon;

COMMIT;

SELECT p.proname,
       has_function_privilege('anon', p.oid, 'EXECUTE')          AS anon_exec,
       has_function_privilege('authenticated', p.oid, 'EXECUTE')  AS authenticated_exec,
       p.proacl::text
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public' AND p.proname = 'get_login_email_by_username';

NOTIFY pgrst, 'reload schema';
