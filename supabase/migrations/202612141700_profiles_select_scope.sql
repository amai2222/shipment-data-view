-- =============================================================================
-- 202612141700_profiles_select_scope
--
-- 问题（P1）：public.profiles 的 RLS 策略 profiles_authenticated_select 为
--   USING (true)，relrowsecurity=t 但 relforcerowsecurity=f。
--   => 任何已登录用户（含 driver / partner / fleet_manager）都可 SELECT 全表，
--      拿到全部 50 个账号的 email / phone / username。
--      username 正是 username-login 的登录标识，等于把"撞库字典"直接发给每个终端用户。
--
-- 方案（三步，先建兼容层再收口，保证零功能回归）：
--   1) 新建 public.profiles_directory 视图：只暴露"人员名录"必需的非敏感列
--      （id / full_name / role / is_active / 企微字段 / created_at），
--      不含 email / phone / username。视图 owner=postgres，绕过底层 RLS，
--      供所有登录用户做姓名下拉、车队长列表等读取。
--   2) 把 profiles_authenticated_select 从 USING (true) 收窄为
--      auth.uid() = id OR public.is_internal_user()。
--   3) 敏感列（email / phone / username）从此只对"本人 + 内部角色
--      admin / finance / business / operator / viewer"可见；
--      is_internal_user() 的现有定义正好覆盖这五类，无需改函数。
--
-- 保持不变的部分（已核对，勿动）：
--   * profiles_internal_write          ：ALL / is_internal_user() —— 写入面本来就已收口
--   * profiles_authenticated_update_own：UPDATE / auth.uid() = id —— 只能改自己
--   * 驱动端所有 profiles 读取均已带 .eq('id', user.id)，只读本人行，收窄后行为不变
-- =============================================================================

BEGIN;

SET LOCAL lock_timeout = '5s';

-- ---- 1. 兼容层：人员名录视图（无敏感列）------------------------------------
CREATE OR REPLACE VIEW public.profiles_directory AS
SELECT
  p.id,
  p.full_name,
  p.role,
  p.is_active,
  p.work_wechat_userid,
  p.work_wechat_name,
  p.work_wechat_department,
  p.created_at
FROM public.profiles p;

-- owner=postgres 且未开 security_invoker，视图以 owner 身份执行，
-- 因此不受 profiles 的行级策略约束（这是刻意设计：它是受控的列子集，不是绕过）。
ALTER VIEW public.profiles_directory OWNER TO postgres;

REVOKE ALL ON public.profiles_directory FROM PUBLIC;
REVOKE ALL ON public.profiles_directory FROM anon;
GRANT SELECT ON public.profiles_directory TO authenticated;

COMMENT ON VIEW public.profiles_directory IS
  '人员名录：只含非敏感列，供所有登录用户读取姓名/角色/企微信息。email、phone、username 不在此视图，需内部角色直读 profiles。';

-- ---- 2. 收窄 profiles 的 SELECT 策略 ---------------------------------------
DROP POLICY IF EXISTS profiles_authenticated_select ON public.profiles;

CREATE POLICY profiles_authenticated_select ON public.profiles
  FOR SELECT
  TO authenticated
  USING (
    auth.uid() = id
    OR public.is_internal_user()
  );

COMMENT ON POLICY profiles_authenticated_select ON public.profiles IS
  '本人或内部角色（admin/finance/business/operator/viewer）可读；其余角色只能通过 profiles_directory 读取非敏感列。';

COMMIT;

-- 让 PostgREST 立刻感知新视图与策略变化
NOTIFY pgrst, 'reload schema';
NOTIFY pgrst, 'reload config';

-- ---- 自检（在事务外执行，切到 authenticated 角色验证 RLS 真实生效）--------
DO $$
DECLARE
  v_driver uuid;
  v_admin uuid;
  v_self  int;
  v_dir   int;
  v_email int;
BEGIN
  SELECT id INTO v_driver FROM public.profiles WHERE role = 'driver' AND is_active LIMIT 1;
  SELECT id INTO v_admin  FROM public.profiles WHERE role = 'admin'  AND is_active LIMIT 1;

  IF v_driver IS NULL OR v_admin IS NULL THEN
    RAISE NOTICE '自检跳过：缺少 driver/admin 样本';
    RETURN;
  END IF;

  -- --- driver 视角：只能看到自己这一行 ---
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claims',
    json_build_object('sub', v_driver, 'role', 'authenticated')::text, true);
  SELECT count(*) INTO v_self FROM public.profiles;
  SELECT count(*) INTO v_dir  FROM public.profiles_directory;
  RESET ROLE;

  -- --- admin 视角：能看到全表 ---
  SET LOCAL ROLE authenticated;
  PERFORM set_config('request.jwt.claims',
    json_build_object('sub', v_admin, 'role', 'authenticated')::text, true);
  SELECT count(*) INTO v_email FROM public.profiles;
  RESET ROLE;

  IF v_self <> 1 THEN
    RAISE EXCEPTION '自检失败：driver 读到 % 行 profiles（期望 1）', v_self;
  END IF;
  IF v_dir < 10 THEN
    RAISE EXCEPTION '自检失败：driver 从 profiles_directory 只读到 % 行（期望全量）', v_dir;
  END IF;
  IF v_email < 10 THEN
    RAISE EXCEPTION '自检失败：admin 只读到 % 行 profiles（期望全量）', v_email;
  END IF;

  RAISE NOTICE '自检通过：driver 直读 profiles=% 行 / 名录视图=% 行 / admin 直读=% 行',
    v_self, v_dir, v_email;
END $$;
