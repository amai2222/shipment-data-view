-- ============================================================================
-- 202612141600_revoke_login_email_lookup_from_anon.sql
--
-- 目的：关闭「用户名 -> 邮箱」的匿名枚举预言机。
--
-- 背景（2026-12-14 生产库实测）：
--   public.profiles 表对 anon 已经是 401（G2 迁移已回收 anon 的表权限），
--   但 SECURITY DEFINER 函数 get_login_email_by_username(p_username text)
--   仍带有 anon 执行权（G3 迁移专门为登录流程放行）：
--
--     curl -X POST .../rest/v1/rpc/get_login_email_by_username \
--          -H "apikey: <anon>" -d '{"p_username":"xxx"}'
--     -> 200 [] 或 [{"email":"...","is_active":true}]
--
--   即：不登录、无任何凭证，逐条试用户名就能拿到该账号的邮箱与启用状态。
--   这是 G2「收回 anon 全部权限」唯一留的口子，属设计遗留。
--
-- 修复前提（已落地）：
--   1) Edge Function username-login 已改为在服务端完成
--      「用户名 -> 邮箱 -> 密码校验 -> 签发令牌」全链路，邮箱不出现在响应里；
--      失败统一 401 Invalid credentials，不区分用户不存在 / 已停用 / 密码错。
--   2) 前端 src/contexts/AuthContext.tsx 的用户名登录分支已改为只调
--      functions.invoke('username-login', { username, password })，
--      不再 fetch rpc/get_login_email_by_username（全仓 0 调用）。
--   3) 入口闸门（supabase/functions/_shared/guard.ts）对 username-login
--      施加 10 次 / 60 秒 / IP 的限速。
--
-- 变更：
--   REVOKE EXECUTE ON FUNCTION public.get_login_email_by_username(text) FROM anon;
--   保留 authenticated / service_role —— 后台运维与 definer 内部调用不受影响。
--
-- 影响面：
--   前端 0 调用、Edge Functions 0 调用（已全仓 grep 确认）。
--   任何仍持有旧前端缓存（会在浏览器里报 401/404）的用户，刷新页面即可。
--
-- 回滚：
--   supabase/migrations/202612141600_revoke_login_email_lookup_from_anon_ROLLBACK.sql
--
-- 变更前 ACL 快照（2026-12-14 实测）：
--   {postgres=X/postgres,authenticated=X/postgres,service_role=X/postgres,anon=X/postgres}
-- ============================================================================

BEGIN;
SET LOCAL lock_timeout = '5s';

REVOKE EXECUTE ON FUNCTION public.get_login_email_by_username(text) FROM anon;
REVOKE EXECUTE ON FUNCTION public.get_login_email_by_username(text) FROM PUBLIC;

COMMIT;

-- ---------------------------------------------------------------------------
-- 自检 1：anon 必须不可执行（has_function_privilege 返回 false）
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_anon boolean;
  v_auth boolean;
BEGIN
  SELECT has_function_privilege('anon', 'public.get_login_email_by_username(text)', 'EXECUTE')
    INTO v_anon;
  SELECT has_function_privilege('authenticated', 'public.get_login_email_by_username(text)', 'EXECUTE')
    INTO v_auth;

  IF v_anon THEN
    RAISE EXCEPTION '自检失败：anon 仍可执行 get_login_email_by_username';
  END IF;
  IF NOT v_auth THEN
    RAISE EXCEPTION '自检失败：authenticated 执行权被误删（应保留）';
  END IF;
  RAISE NOTICE '自检通过：anon 执行权已回收，authenticated / service_role 保留';
END $$;

-- ---------------------------------------------------------------------------
-- 自检 2：该函数不应再出现在「anon 可执行的 public 函数」清单里
-- ---------------------------------------------------------------------------
SELECT p.proname AS still_anon_executable
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname = 'get_login_email_by_username'
  AND has_function_privilege('anon', p.oid, 'EXECUTE');
-- 期望：0 行

SELECT p.proname, p.proacl::text
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public' AND p.proname = 'get_login_email_by_username';

NOTIFY pgrst, 'reload schema';
