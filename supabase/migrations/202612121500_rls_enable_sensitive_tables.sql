-- ============================================================================
-- 202612121500_rls_enable_sensitive_tables.sql
-- 用途：把 public 下 25 张"RLS=off"的表开启行级权限并配好策略，
--       堵住"登录用户直接改表绕过后端函数权限/资金校验"的漏洞。
--
-- 原则
--   1) 读取不变：每张表都有 FOR SELECT TO authenticated USING (true)，
--      已登录用户能看到的数据范围与开启前（RLS=off，全表可见）完全一致。
--   2) 敏感表（权限/资金/银行账号/菜单/日志/令牌）：不保留任何对所有登录用户放开的写策略，
--      只给内部角色 is_internal_user()（admin/finance/business/operator/viewer）写权限；
--      前端不直接写的表连内部角色也不给写，只能走 SECURITY DEFINER 后端函数。
--   3) 用户自有数据表（notifications / saved_searches / partner_chains / scale_records）：
--      保留原有策略，行为与现在一致。project_partners 原本也归在这一类，核查发现它带资金重算
--      触发器且前端不直接写，已改按敏感表处理（见第 14 段）。
--   4) profiles：任何人只能改自己这一行；role / username 另由触发器
--      public.protect_profiles_identity_rls2() 保护（见下）。
--
-- 不修改任何业务数据行、不修改任何已有业务函数。
-- 回滚：ubantu ~/zkzy-backups/rollback-rls2-20261212.sql（单事务）
-- 执行前快照：ubantu ~/zkzy-backups/zkzy-rls2-before-20261212.sql
-- ============================================================================
BEGIN;
SET LOCAL lock_timeout = '5s';

-- ----------------------------------------------------------------------------
-- 0. profiles 身份字段保护触发器（先建函数，后面开 RLS 时即已生效）
--    规则（"直接写"指不经 SECURITY DEFINER 函数、以登录角色执行的语句）：
--      · 直接写时，任何人（含 admin）都不能改自己这一行的 role / username / is_active；
--      · 直接写时，只有 is_admin() 为真的调用者能改"他人"行的 role / username；
--      · 直接写时，非 admin 不能 INSERT role='admin' 的行；
--      · 在 SECURITY DEFINER 函数内部，或以 postgres / service_role（superuser / bypassrls）执行时不受限。
--    区分方式：PostgREST 处理已登录请求时执行 SET LOCAL ROLE authenticated，所以
--    current_user = 'authenticated' 即为"登录用户直接写"；SECURITY DEFINER 函数执行期间
--    current_user 是函数属主。实测 is_security_invoker 在 definer 函数内为空，不能用它区分。
-- ----------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.protect_profiles_identity_rls2()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public, auth
AS $function$
DECLARE
  v_privileged boolean;
BEGIN
  v_privileged := current_user <> 'authenticated'::name
    OR EXISTS (
      SELECT 1 FROM pg_catalog.pg_roles r
      WHERE r.rolname = current_user AND (r.rolsuper OR r.rolbypassrls)
    );
  IF v_privileged THEN
    RETURN COALESCE(NEW, OLD);
  END IF;

  IF TG_OP = 'INSERT' THEN
    IF NEW.role = 'admin' AND NOT public.is_admin() THEN
      RAISE EXCEPTION 'profiles.role 只能由管理员或后端函数设置' USING ERRCODE = '42501';
    END IF;
    RETURN NEW;
  END IF;

  IF NEW.id = auth.uid() THEN
    -- 自己这一行：role / username / is_active 不允许直接改
    IF NEW.role IS DISTINCT FROM OLD.role THEN
      RAISE EXCEPTION '不允许直接修改自己的 profiles.role，请由管理员操作' USING ERRCODE = '42501';
    END IF;
    IF NEW.username IS DISTINCT FROM OLD.username THEN
      RAISE EXCEPTION '不允许直接修改自己的 profiles.username，请由管理员操作' USING ERRCODE = '42501';
    END IF;
    IF NEW.is_active IS DISTINCT FROM OLD.is_active THEN
      RAISE EXCEPTION '不允许直接修改自己的 profiles.is_active，请由管理员操作' USING ERRCODE = '42501';
    END IF;
  ELSE
    -- 他人行：role / username 仅管理员可直接改
    IF (NEW.role IS DISTINCT FROM OLD.role OR NEW.username IS DISTINCT FROM OLD.username)
       AND NOT public.is_admin() THEN
      RAISE EXCEPTION '只有管理员可以直接修改他人的 profiles.role / username' USING ERRCODE = '42501';
    END IF;
  END IF;

  RETURN NEW;
END;
$function$;
REVOKE ALL PRIVILEGES ON FUNCTION public.protect_profiles_identity_rls2() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.protect_profiles_identity_rls2() TO authenticated, service_role;

DROP TRIGGER IF EXISTS rls2_protect_profiles_identity ON public.profiles;
CREATE TRIGGER rls2_protect_profiles_identity
  BEFORE INSERT OR UPDATE ON public.profiles
  FOR EACH ROW EXECUTE FUNCTION public.protect_profiles_identity_rls2();

-- ----------------------------------------------------------------------------
-- 1. menu_config：菜单配置（改它会影响所有角色的菜单可见性，敏感）
--    SELECT：所有登录用户全表；写：仅内部角色（前端 /settings/menu-config 直接 insert/update/delete）
-- ----------------------------------------------------------------------------
ALTER TABLE public.menu_config ENABLE ROW LEVEL SECURITY;
CREATE POLICY "menu_config_authenticated_select" ON public.menu_config
  FOR SELECT TO authenticated USING (true);
CREATE POLICY "menu_config_internal_write" ON public.menu_config
  FOR ALL TO authenticated
  USING (is_internal_user()) WITH CHECK (is_internal_user());

-- ----------------------------------------------------------------------------
-- 2. notifications：通知（用户自有数据）
--    原有 3 条策略保留（系统可写、本人可读/改自己的）。原 SELECT 只能看自己的，
--    而现在登录用户全表可见，补一条全表 SELECT 保持读取范围不变。
-- ----------------------------------------------------------------------------
ALTER TABLE public.notifications ENABLE ROW LEVEL SECURITY;
CREATE POLICY "notifications_authenticated_select" ON public.notifications
  FOR SELECT TO authenticated USING (true);

-- ----------------------------------------------------------------------------
-- 3. operation_logs：操作日志（只应随后端函数写入，前端不直接写）
-- ----------------------------------------------------------------------------
ALTER TABLE public.operation_logs ENABLE ROW LEVEL SECURITY;
CREATE POLICY "operation_logs_authenticated_select" ON public.operation_logs
  FOR SELECT TO authenticated USING (true);

-- ----------------------------------------------------------------------------
-- 4. partner_balance_transactions：货主余额流水（资金表，只应随后端函数写入）
-- ----------------------------------------------------------------------------
ALTER TABLE public.partner_balance_transactions ENABLE ROW LEVEL SECURITY;
CREATE POLICY "partner_balance_transactions_authenticated_select" ON public.partner_balance_transactions
  FOR SELECT TO authenticated USING (true);

-- ----------------------------------------------------------------------------
-- 5. partner_balance：货主余额（资金表，只应随后端函数写入）
-- ----------------------------------------------------------------------------
ALTER TABLE public.partner_balance ENABLE ROW LEVEL SECURITY;
CREATE POLICY "partner_balance_authenticated_select" ON public.partner_balance
  FOR SELECT TO authenticated USING (true);

-- ----------------------------------------------------------------------------
-- 6. partner_bank_details：合作方银行账号 / 税号（敏感）
--    原策略 "Authenticated users can manage partner_bank_details" 对所有登录用户放开全部写权限 -> 删除，
--    改为仅内部角色可写（前端 /partners、/partners/hierarchy、移动端 /m/partners 直接 upsert/insert）。
--    两条 finance/admin 策略原样保留。
-- ----------------------------------------------------------------------------
ALTER TABLE public.partner_bank_details ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Authenticated users can manage partner_bank_details" ON public.partner_bank_details;
CREATE POLICY "partner_bank_details_authenticated_select" ON public.partner_bank_details
  FOR SELECT TO authenticated USING (true);
CREATE POLICY "partner_bank_details_internal_write" ON public.partner_bank_details
  FOR ALL TO authenticated
  USING (is_internal_user()) WITH CHECK (is_internal_user());

-- ----------------------------------------------------------------------------
-- 7. partner_chains：项目链路（按现有策略保持行为不变）
-- ----------------------------------------------------------------------------
ALTER TABLE public.partner_chains ENABLE ROW LEVEL SECURITY;

-- ----------------------------------------------------------------------------
-- 8. partners：合作方主数据（敏感：user_id 绑定、层级、合作方类型）
--    原策略 "Authenticated users can read and modify partners" 对所有登录用户放开全部写权限 -> 删除，
--    改为仅内部角色可写（前端 /partners、/partners/hierarchy、移动端 /m/partners 直接 insert/update/delete）。
--    "Finance can view all partners" 原样保留。
--    货主门户修改主题走 SECURITY DEFINER 函数 partner_set_theme，不受影响。
-- ----------------------------------------------------------------------------
ALTER TABLE public.partners ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Authenticated users can read and modify partners" ON public.partners;
CREATE POLICY "partners_authenticated_select" ON public.partners
  FOR SELECT TO authenticated USING (true);
CREATE POLICY "partners_internal_write" ON public.partners
  FOR ALL TO authenticated
  USING (is_internal_user()) WITH CHECK (is_internal_user());

-- ----------------------------------------------------------------------------
-- 9. payment_items：付款申请明细（只应随后端函数写入，前端不直接写）
-- ----------------------------------------------------------------------------
ALTER TABLE public.payment_items ENABLE ROW LEVEL SECURITY;
CREATE POLICY "payment_items_authenticated_select" ON public.payment_items
  FOR SELECT TO authenticated USING (true);

-- ----------------------------------------------------------------------------
-- 10. payment_records：付款记录（资金表）
--     原策略 "Authenticated users can manage payment_records"（全部登录用户可写）
--     和 "Users can manage their own payment_records"（本人可写 user_id=自己 的行）-> 删除。
--     前端 /finance/payment-invoice/:requestId 由内部角色（finance.payment_invoice 权限）直接 insert，
--     故保留内部角色写权限。"Finance can view all payment records" 原样保留。
-- ----------------------------------------------------------------------------
ALTER TABLE public.payment_records ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Authenticated users can manage payment_records" ON public.payment_records;
DROP POLICY IF EXISTS "Users can manage their own payment_records" ON public.payment_records;
CREATE POLICY "payment_records_authenticated_select" ON public.payment_records
  FOR SELECT TO authenticated USING (true);
CREATE POLICY "payment_records_internal_write" ON public.payment_records
  FOR ALL TO authenticated
  USING (is_internal_user()) WITH CHECK (is_internal_user());

-- ----------------------------------------------------------------------------
-- 11. payment_requests：付款申请单（审批状态，敏感）
--     原策略 "Finance can view all payment requests" 是 FOR ALL（含写）-> 删除，改为只读。
--     前端对 payment_requests 只有读取，创建/付款/审批/作废全部走 SECURITY DEFINER 函数。
-- ----------------------------------------------------------------------------
ALTER TABLE public.payment_requests ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Finance can view all payment requests" ON public.payment_requests;
CREATE POLICY "payment_requests_authenticated_select" ON public.payment_requests
  FOR SELECT TO authenticated USING (true);

-- ----------------------------------------------------------------------------
-- 12. permission_audit_logs：权限审计日志
--     SELECT：所有登录用户全表（与现在一致）。
--     前端没有直接写它（useAuditLogs.ts 里"表为空时插示例数据"的代码，表非空时不会执行）。
--     写：仅 admin。原因：现有 profiles 上的非 definer 触发器 handle_profile_role_change_safe()
--     在角色变更时会以"当前调用者"身份往本表写审计记录，admin 在用户管理页直接改他人角色
--     时这条审计必须能写进去，否则改角色会整体失败。
-- ----------------------------------------------------------------------------
ALTER TABLE public.permission_audit_logs ENABLE ROW LEVEL SECURITY;
CREATE POLICY "permission_audit_logs_authenticated_select" ON public.permission_audit_logs
  FOR SELECT TO authenticated USING (true);
CREATE POLICY "permission_audit_logs_admin_write" ON public.permission_audit_logs
  FOR ALL TO authenticated
  USING (is_admin()) WITH CHECK (is_admin());

-- ----------------------------------------------------------------------------
-- 13. profiles：用户档案（含 role / username / is_active，敏感）
--     原策略 "Users can manage their own profile" 是 FOR ALL（本人可写自己的行，含把 role 改成 admin，
--     以及在自己还没有档案行时插入一行 role=admin）-> 删除，拆成：
--       · profiles_authenticated_select ：所有登录用户全表可读（与现在一致）
--       · profiles_authenticated_update_own ：任何人只能 UPDATE 自己这一行（前端移动端个人资料页
--         直接 update full_name / avatar_url）
--       · profiles_internal_write ：内部角色可写（前端用户管理页直接改他人资料/状态/角色）
--     role / username / is_active 另由触发器 rls2_protect_profiles_identity 保护。
--     新用户注册建档由 auth.users 上的 SECURITY DEFINER 触发器 handle_new_user() 完成，不受影响。
-- ----------------------------------------------------------------------------
ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Users can manage their own profile" ON public.profiles;
CREATE POLICY "profiles_authenticated_select" ON public.profiles
  FOR SELECT TO authenticated USING (true);
CREATE POLICY "profiles_authenticated_update_own" ON public.profiles
  FOR UPDATE TO authenticated
  USING (auth.uid() = id) WITH CHECK (auth.uid() = id);
CREATE POLICY "profiles_internal_write" ON public.profiles
  FOR ALL TO authenticated
  USING (is_internal_user()) WITH CHECK (is_internal_user());

-- ----------------------------------------------------------------------------
-- 14. project_partners：项目-合作方计价配置（实为资金口）
--     它上面有 SECURITY DEFINER 触发器 auto_recalc_on_project_partner_change_1120()，
--     改 tax_rate / unit_price / profit_rate / level / partner_id 会重算整条链路的运单成本，
--     再经 logistics_partner_costs 上的余额触发器改变 partner_balance。
--     原策略 "Authenticated users can manage project_partners" 对所有登录用户放开全部写权限 -> 删除，
--     改为仅内部角色可写。前端 src 里对 project_partners 只有读取、没有直接写入，
--     创建/修改走 SECURITY DEFINER 函数，不受影响。"Finance can view all project partners" 原样保留。
-- ----------------------------------------------------------------------------
ALTER TABLE public.project_partners ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "Authenticated users can manage project_partners" ON public.project_partners;
CREATE POLICY "project_partners_authenticated_select" ON public.project_partners
  FOR SELECT TO authenticated USING (true);
CREATE POLICY "project_partners_internal_write" ON public.project_partners
  FOR ALL TO authenticated
  USING (is_internal_user()) WITH CHECK (is_internal_user());

-- ----------------------------------------------------------------------------
-- 15. projects：项目主数据（敏感）
--     SELECT：所有登录用户全表。
--     写：内部角色；车队长（fleet_manager）的角色模板里有 maintenance.projects，
--     /projects 页面对项目基本信息的直接 update 也要保持可用，故按身份放开车队长。
--     （前端 /projects 直接 update 基本信息/状态、delete；新建项目走 RPC。）
-- ----------------------------------------------------------------------------
ALTER TABLE public.projects ENABLE ROW LEVEL SECURITY;
CREATE POLICY "projects_authenticated_select" ON public.projects
  FOR SELECT TO authenticated USING (true);
CREATE POLICY "projects_authenticated_write" ON public.projects
  FOR ALL TO authenticated
  USING (
    is_internal_user()
    OR EXISTS (SELECT 1 FROM public.profiles fp WHERE fp.id = auth.uid() AND fp.role = 'fleet_manager')
  )
  WITH CHECK (
    is_internal_user()
    OR EXISTS (SELECT 1 FROM public.profiles fp WHERE fp.id = auth.uid() AND fp.role = 'fleet_manager')
  );

-- ----------------------------------------------------------------------------
-- 16. role_permission_templates：角色权限模板（改它等于改整个角色的权限，敏感）
--     原 SELECT 策略（对所有角色全表可读）保留；写：仅内部角色
--     （前端 /settings/role-templates、权限管理组件直接 upsert/update/insert/delete）。
-- ----------------------------------------------------------------------------
ALTER TABLE public.role_permission_templates ENABLE ROW LEVEL SECURITY;
CREATE POLICY "role_permission_templates_internal_write" ON public.role_permission_templates
  FOR ALL TO authenticated
  USING (is_internal_user()) WITH CHECK (is_internal_user());

-- ----------------------------------------------------------------------------
-- 17. saved_searches：保存的查询条件（用户自有数据）
--     原有 5 条策略已覆盖读写，保持不变。
-- ----------------------------------------------------------------------------
ALTER TABLE public.saved_searches ENABLE ROW LEVEL SECURITY;

-- ----------------------------------------------------------------------------
-- 18. scale_records：磅单（用户自有数据：司机/车队长过磅会直接写）
--     原有两条 FOR ALL 策略已覆盖读写，保持不变。
-- ----------------------------------------------------------------------------
ALTER TABLE public.scale_records ENABLE ROW LEVEL SECURITY;

-- ----------------------------------------------------------------------------
-- 19. tracking_token_cache：外部定位令牌缓存（含 token_value，只应由后端写入）
-- ----------------------------------------------------------------------------
ALTER TABLE public.tracking_token_cache ENABLE ROW LEVEL SECURITY;
CREATE POLICY "tracking_token_cache_authenticated_select" ON public.tracking_token_cache
  FOR SELECT TO authenticated USING (true);

-- ----------------------------------------------------------------------------
-- 20. user_partners：用户-合作方绑定表（改它可冒用别人的合作方，敏感，只应随后端函数写入）
-- ----------------------------------------------------------------------------
ALTER TABLE public.user_partners ENABLE ROW LEVEL SECURITY;
CREATE POLICY "user_partners_authenticated_select" ON public.user_partners
  FOR SELECT TO authenticated USING (true);

-- ----------------------------------------------------------------------------
-- 21. user_permissions：用户自定义权限（敏感）
--     原 SELECT 策略（只看自己的）保留；补全表 SELECT 保持读取范围；
--     写：仅内部角色（前端 /settings/users、/settings/permissions、移动端用户管理直接 upsert/insert/update/delete）。
-- ----------------------------------------------------------------------------
ALTER TABLE public.user_permissions ENABLE ROW LEVEL SECURITY;
CREATE POLICY "user_permissions_authenticated_select" ON public.user_permissions
  FOR SELECT TO authenticated USING (true);
CREATE POLICY "user_permissions_internal_write" ON public.user_permissions
  FOR ALL TO authenticated
  USING (is_internal_user()) WITH CHECK (is_internal_user());

-- ----------------------------------------------------------------------------
-- 22. user_projects：用户-项目分配（敏感）
--     SELECT：所有登录用户全表；写：仅内部角色
--     （前端项目分配、角色管理、项目状态管理直接 upsert/insert/delete）。
-- ----------------------------------------------------------------------------
ALTER TABLE public.user_projects ENABLE ROW LEVEL SECURITY;
CREATE POLICY "user_projects_authenticated_select" ON public.user_projects
  FOR SELECT TO authenticated USING (true);
CREATE POLICY "user_projects_internal_write" ON public.user_projects
  FOR ALL TO authenticated
  USING (is_internal_user()) WITH CHECK (is_internal_user());

-- ----------------------------------------------------------------------------
-- 23. user_roles：用户角色表（敏感，只应随后端函数写入，前端不直接写）
-- ----------------------------------------------------------------------------
ALTER TABLE public.user_roles ENABLE ROW LEVEL SECURITY;
CREATE POLICY "user_roles_authenticated_select" ON public.user_roles
  FOR SELECT TO authenticated USING (true);

-- ----------------------------------------------------------------------------
-- 24. v_p_policy_count：之前排查留下的临时表（relkind=r），保持可读、不可直接写
-- ----------------------------------------------------------------------------
ALTER TABLE public.v_p_policy_count ENABLE ROW LEVEL SECURITY;
CREATE POLICY "v_p_policy_count_authenticated_select" ON public.v_p_policy_count
  FOR SELECT TO authenticated USING (true);

-- ----------------------------------------------------------------------------
-- 25. vehicle_tracking_id_mappings：车牌-外部定位 ID 映射（只应由后端同步函数写入）
-- ----------------------------------------------------------------------------
ALTER TABLE public.vehicle_tracking_id_mappings ENABLE ROW LEVEL SECURITY;
CREATE POLICY "vehicle_tracking_id_mappings_authenticated_select" ON public.vehicle_tracking_id_mappings
  FOR SELECT TO authenticated USING (true);

COMMIT;

NOTIFY pgrst, 'reload schema';
