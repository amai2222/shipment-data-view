-- ============================================================================
-- 20261214_p0_rpc_backfill.sql
--
-- 目的：补齐 05-frontend.md §P0-FE-1「17 个前端调用的 RPC 在库中不存在」中
--       属于「A 类真缺失」的函数（其余为 B 类改名、C 类死代码，已在代码侧处理）。
--
-- 背景：src/services/ContractPermissionService.ts 整页合同权限管理、
--       src/partner/App.tsx + partner/pages/Profile.tsx 的伙伴端主题，
--       均调用 public 下不存在的函数 → PostgREST 返回
--       `404 PGRST202 could not find the function`，功能整体不可用。
--
-- 涉及调用点（file:line）：
--   has_contract_permission                    src/services/ContractPermissionService.ts:43
--   get_contract_permissions                   src/services/ContractPermissionService.ts:60
--   get_contract_category_permission_templates src/services/ContractPermissionService.ts:90
--   update_contract_permission                 src/services/ContractPermissionService.ts:126
--   delete_contract_permission                 src/services/ContractPermissionService.ts:145
--   set_contract_owner_permission              src/services/ContractPermissionService.ts:164
--   get_contract_permission_sync_status        src/services/ContractPermissionService.ts:206
--   refresh_contract_permission_cache          src/services/ContractPermissionService.ts:219
--   partner_get_theme                          src/partner/App.tsx:100
--   partner_set_theme                          src/partner/pages/Profile.tsx:94
--
-- 安全模型（重要）：
--   全部 SECURITY DEFINER + `SET search_path = public, auth`（显式固定，防注入），
--   因此 RLS 对这些函数不生效，**权限必须由函数自己校验**：
--     · auth.uid() IS NULL  → 抛 42501（anon 不允许调用）
--     · 写操作 → 要求调用者为内部员工（profiles.role ∈ admin/finance/business/
--       operator/viewer），非内部员工抛 42501
--     · 读操作 → 内部员工可读任意合同；非内部员工只能读自己名下的权限
--
-- 幂等性：全部 CREATE OR REPLACE / CREATE TABLE IF NOT EXISTS / ADD COLUMN IF NOT EXISTS，
--         可重复执行。
-- ============================================================================

-- ============================================================================
-- 第 0 段：前端反推出的列（contract_permissions 缺 expires_at / description）
--   依据：src/services/ContractPermissionService.ts:126 updateContractPermission
--         传 p_expires_at / p_description，src/types/permissions.ts ContractPermission
--         声明 expires_at?: string / description?: string。
--   注意：expires_at / description 两列由前端调用反推得出，需人工确认是否与
--         生产表实际设计一致（生产 types.ts 中该表无这两列）。
-- ============================================================================
ALTER TABLE public.contract_permissions
    ADD COLUMN IF NOT EXISTS expires_at timestamptz,
    ADD COLUMN IF NOT EXISTS description text;

COMMENT ON COLUMN public.contract_permissions.expires_at IS
  '权限过期时间；由前端 ContractPermission.expires_at 反推，2026-12-14 补列';
COMMENT ON COLUMN public.contract_permissions.description IS
  '权限说明；由前端 ContractPermission.description 反推，2026-12-14 补列';

-- ============================================================================
-- 第 1 段：内部员工判定（不依赖 public.is_internal_user —— 该函数在
--   生产库/types.ts 中并不存在，直接依赖会导致运行期 function not found）
-- ============================================================================
CREATE OR REPLACE FUNCTION public.contract_is_internal_caller()
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
STABLE
AS $fn$
DECLARE
    v_role text;
BEGIN
    IF auth.uid() IS NULL THEN
        RETURN false;
    END IF;
    SELECT p.role::text INTO v_role FROM public.profiles p WHERE p.id = auth.uid();
    RETURN COALESCE(v_role IN ('admin', 'finance', 'business', 'operator', 'viewer'), false);
END;
$fn$;

COMMENT ON FUNCTION public.contract_is_internal_caller() IS
  '调用者是否内部员工（admin/finance/business/operator/viewer）。供 contract_* RPC 做权限守卫；不依赖 is_internal_user()';

-- ============================================================================
-- 第 2 段：has_contract_permission
--   调用点：src/services/ContractPermissionService.ts:43
--   入参：p_user_id / p_contract_id / p_permission_type
--   返回：boolean（前端 `return data || false`）
--   判定顺序：合同所有者 → 直接授权（未过期且启用）→ 分类模板默认权限
-- ============================================================================
CREATE OR REPLACE FUNCTION public.has_contract_permission(
    p_user_id uuid,
    p_contract_id uuid,
    p_permission_type text
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
STABLE
AS $fn$
DECLARE
    v_caller uuid := auth.uid();
    v_is_internal boolean;
BEGIN
    IF v_caller IS NULL THEN
        RAISE EXCEPTION '权限不足：未登录' USING ERRCODE = '42501';
    END IF;

    v_is_internal := public.contract_is_internal_caller();

    -- 非内部员工只能查自己
    IF NOT v_is_internal AND p_user_id IS DISTINCT FROM v_caller THEN
        RAISE EXCEPTION '权限不足：只能查询本人合同权限' USING ERRCODE = '42501';
    END IF;

    IF p_user_id IS NULL OR p_contract_id IS NULL OR p_permission_type IS NULL THEN
        RETURN false;
    END IF;

    -- 1) 合同所有者：owner_permissions 声明了该权限
    IF EXISTS (
        SELECT 1 FROM public.contract_owner_permissions cop
        WHERE cop.contract_id = p_contract_id
          AND cop.owner_id = p_user_id
          AND p_permission_type = ANY (cop.permissions)
    ) THEN
        RETURN true;
    END IF;

    -- 2) 直接授权：启用且未过期；manage 隐含其余权限
    IF EXISTS (
        SELECT 1 FROM public.contract_permissions cp
        WHERE cp.contract_id = p_contract_id
          AND cp.user_id = p_user_id
          AND COALESCE(cp.is_active, true)
          AND (cp.expires_at IS NULL OR cp.expires_at > now())
          AND (cp.permission_type = p_permission_type OR cp.permission_type = 'manage')
    ) THEN
        RETURN true;
    END IF;

    -- 3) 合同分类模板默认权限
    IF EXISTS (
        SELECT 1
        FROM public.contracts c
        JOIN public.contract_category_permission_templates t
          ON t.category = c.category
        WHERE c.id = p_contract_id
          AND COALESCE(t.is_active, true)
          AND p_permission_type = ANY (COALESCE(t.default_permissions, ARRAY[]::text[]))
    ) THEN
        RETURN true;
    END IF;

    RETURN false;
END;
$fn$;

COMMENT ON FUNCTION public.has_contract_permission(uuid, uuid, text) IS
  '判断用户对合同是否有指定权限：所有者授权 → 直接授权（未过期/已启用，manage 含全部）→ 分类模板默认权限。非内部员工仅可查本人';

-- ============================================================================
-- 第 3 段：get_contract_permissions
--   调用点：src/services/ContractPermissionService.ts:60
--   入参：p_contract_id
--   返回：contract_permissions 行 + user_name（profiles.full_name）
--         对齐 src/types/permissions.ts ContractPermission
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_contract_permissions(p_contract_id uuid)
RETURNS TABLE (
    id uuid,
    contract_id uuid,
    user_id uuid,
    permission_type text,
    department text,
    is_active boolean,
    expires_at timestamptz,
    description text,
    created_at timestamptz,
    updated_at timestamptz,
    user_name text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
STABLE
AS $fn$
DECLARE
    v_caller uuid := auth.uid();
BEGIN
    IF v_caller IS NULL THEN
        RAISE EXCEPTION '权限不足：未登录' USING ERRCODE = '42501';
    END IF;

    IF NOT public.contract_is_internal_caller()
       AND NOT EXISTS (
           SELECT 1 FROM public.contract_permissions cp2
           WHERE cp2.contract_id = p_contract_id AND cp2.user_id = v_caller
       )
       AND NOT EXISTS (
           SELECT 1 FROM public.contract_owner_permissions cop
           WHERE cop.contract_id = p_contract_id AND cop.owner_id = v_caller
       ) THEN
        RAISE EXCEPTION '权限不足：无权查看该合同的权限清单' USING ERRCODE = '42501';
    END IF;

    RETURN QUERY
    SELECT cp.id,
           cp.contract_id,
           cp.user_id,
           cp.permission_type::text,
           cp.department,
           COALESCE(cp.is_active, true),
           cp.expires_at,
           cp.description,
           cp.created_at,
           cp.updated_at,
           pr.full_name
    FROM public.contract_permissions cp
    LEFT JOIN public.profiles pr ON pr.id = cp.user_id
    WHERE cp.contract_id = p_contract_id
    ORDER BY cp.created_at DESC;
END;
$fn$;

COMMENT ON FUNCTION public.get_contract_permissions(uuid) IS
  '列出合同的所有直接授权（含用户名）。内部员工可读任意合同，外部用户仅可读自己参与过的合同';

-- ============================================================================
-- 第 4 段：get_contract_category_permission_templates
--   调用点：src/services/ContractPermissionService.ts:90
--   入参：p_category（可空 → 返回全部）
--   返回：contract_category_permission_templates 行
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_contract_category_permission_templates(p_category text DEFAULT NULL)
RETURNS TABLE (
    id uuid,
    category text,
    template_name text,
    description text,
    default_permissions text[],
    role_permissions jsonb,
    is_active boolean,
    created_at timestamptz,
    updated_at timestamptz
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
STABLE
AS $fn$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION '权限不足：未登录' USING ERRCODE = '42501';
    END IF;

    RETURN QUERY
    SELECT t.id,
           t.category::text,
           t.template_name,
           t.description,
           COALESCE(t.default_permissions, ARRAY[]::text[]),
           COALESCE(t.role_permissions, '{}'::jsonb),
           COALESCE(t.is_active, true),
           t.created_at,
           t.updated_at
    FROM public.contract_category_permission_templates t
    WHERE p_category IS NULL
       OR p_category = ''
       OR t.category::text = p_category
    ORDER BY t.category, t.template_name;
END;
$fn$;

COMMENT ON FUNCTION public.get_contract_category_permission_templates(text) IS
  '按合同分类返回权限模板；p_category 为空时返回全部。已登录用户可读';

-- ============================================================================
-- 第 5 段：update_contract_permission
--   调用点：src/services/ContractPermissionService.ts:126
--   入参：p_permission_id / p_permission_type / p_expires_at / p_description / p_is_active
--   返回：boolean（成功 true；权限不存在 false）
--   语义：NULL 参数表示「不修改该字段」（COALESCE 逐列更新）
-- ============================================================================
CREATE OR REPLACE FUNCTION public.update_contract_permission(
    p_permission_id uuid,
    p_permission_type text DEFAULT NULL,
    p_expires_at timestamptz DEFAULT NULL,
    p_description text DEFAULT NULL,
    p_is_active boolean DEFAULT NULL
)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $fn$
DECLARE
    v_rows int;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION '权限不足：未登录' USING ERRCODE = '42501';
    END IF;
    IF NOT public.contract_is_internal_caller() THEN
        RAISE EXCEPTION '权限不足：仅内部员工可修改合同权限' USING ERRCODE = '42501';
    END IF;
    IF p_permission_id IS NULL THEN
        RETURN false;
    END IF;

    UPDATE public.contract_permissions cp
       SET permission_type = COALESCE(p_permission_type, cp.permission_type),
           expires_at      = COALESCE(p_expires_at, cp.expires_at),
           description     = COALESCE(p_description, cp.description),
           is_active       = COALESCE(p_is_active, cp.is_active),
           updated_at      = now()
     WHERE cp.id = p_permission_id;

    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RETURN v_rows > 0;
END;
$fn$;

COMMENT ON FUNCTION public.update_contract_permission(uuid, text, timestamptz, text, boolean) IS
  '更新合同权限；NULL 入参表示不修改该列。仅内部员工可调用';

-- ============================================================================
-- 第 6 段：delete_contract_permission
--   调用点：src/services/ContractPermissionService.ts:145
--   入参：p_permission_id
--   返回：boolean
-- ============================================================================
CREATE OR REPLACE FUNCTION public.delete_contract_permission(p_permission_id uuid)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $fn$
DECLARE
    v_rows int;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION '权限不足：未登录' USING ERRCODE = '42501';
    END IF;
    IF NOT public.contract_is_internal_caller() THEN
        RAISE EXCEPTION '权限不足：仅内部员工可删除合同权限' USING ERRCODE = '42501';
    END IF;
    IF p_permission_id IS NULL THEN
        RETURN false;
    END IF;

    DELETE FROM public.contract_permissions cp WHERE cp.id = p_permission_id;
    GET DIAGNOSTICS v_rows = ROW_COUNT;
    RETURN v_rows > 0;
END;
$fn$;

COMMENT ON FUNCTION public.delete_contract_permission(uuid) IS
  '删除一条合同直接授权。仅内部员工可调用';

-- ============================================================================
-- 第 7 段：set_contract_owner_permission
--   调用点：src/services/ContractPermissionService.ts:164
--   入参：p_contract_id / p_owner_id / p_permissions（默认全权限）
--   返回：uuid（contract_owner_permissions.id；前端 `return data`）
-- ============================================================================
CREATE OR REPLACE FUNCTION public.set_contract_owner_permission(
    p_contract_id uuid,
    p_owner_id uuid,
    p_permissions text[] DEFAULT ARRAY['view', 'edit', 'delete', 'download', 'manage']
)
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $fn$
DECLARE
    v_id uuid;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION '权限不足：未登录' USING ERRCODE = '42501';
    END IF;
    IF NOT public.contract_is_internal_caller() THEN
        RAISE EXCEPTION '权限不足：仅内部员工可设置合同所有者权限' USING ERRCODE = '42501';
    END IF;
    IF p_contract_id IS NULL OR p_owner_id IS NULL THEN
        RAISE EXCEPTION '参数错误：contract_id 与 owner_id 不能为空' USING ERRCODE = '22023';
    END IF;

    INSERT INTO public.contract_owner_permissions (contract_id, owner_id, permissions)
    VALUES (p_contract_id, p_owner_id, COALESCE(p_permissions, ARRAY['view', 'edit', 'delete', 'download', 'manage']))
    ON CONFLICT (contract_id, owner_id)
    DO UPDATE SET permissions = EXCLUDED.permissions,
                  updated_at  = now()
    RETURNING id INTO v_id;

    RETURN v_id;
END;
$fn$;

COMMENT ON FUNCTION public.set_contract_owner_permission(uuid, uuid, text[]) IS
  '设置（upsert）合同所有者权限，返回记录 id。仅内部员工可调用';

-- 幂等补唯一键：ON CONFLICT (contract_id, owner_id) 需要唯一索引
DO $uq$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_indexes
        WHERE schemaname = 'public'
          AND tablename = 'contract_owner_permissions'
          AND indexname = 'contract_owner_permissions_contract_owner_uk'
    ) THEN
        -- 先清理历史重复，避免建唯一索引失败
        DELETE FROM public.contract_owner_permissions a
        USING public.contract_owner_permissions b
        WHERE a.contract_id = b.contract_id
          AND a.owner_id = b.owner_id
          AND a.ctid > b.ctid;

        CREATE UNIQUE INDEX contract_owner_permissions_contract_owner_uk
            ON public.contract_owner_permissions (contract_id, owner_id);
    END IF;
END;
$uq$;

-- ============================================================================
-- 第 8 段：get_contract_permission_sync_status
--   调用点：src/services/ContractPermissionService.ts:206
--   返回结构（src/types/permissions.ts ContractPermissionSyncStatus）：
--     table_name / last_sync / sync_count / minutes_since_sync
--   实现：以三张权限表的最大 updated_at 与行数作为「同步水位」
-- ============================================================================
CREATE OR REPLACE FUNCTION public.get_contract_permission_sync_status()
RETURNS TABLE (
    table_name text,
    last_sync timestamptz,
    sync_count bigint,
    minutes_since_sync numeric
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
STABLE
AS $fn$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION '权限不足：未登录' USING ERRCODE = '42501';
    END IF;

    RETURN QUERY
    SELECT 'contract_permissions'::text,
           max(COALESCE(cp.updated_at, cp.created_at)),
           count(*),
           ROUND(EXTRACT(EPOCH FROM (now() - max(COALESCE(cp.updated_at, cp.created_at)))) / 60.0, 2)
    FROM public.contract_permissions cp
    UNION ALL
    SELECT 'contract_owner_permissions'::text,
           max(COALESCE(cop.updated_at, cop.created_at)),
           count(*),
           ROUND(EXTRACT(EPOCH FROM (now() - max(COALESCE(cop.updated_at, cop.created_at)))) / 60.0, 2)
    FROM public.contract_owner_permissions cop
    UNION ALL
    SELECT 'contract_category_permission_templates'::text,
           max(COALESCE(t.updated_at, t.created_at)),
           count(*),
           ROUND(EXTRACT(EPOCH FROM (now() - max(COALESCE(t.updated_at, t.created_at)))) / 60.0, 2)
    FROM public.contract_category_permission_templates t;
END;
$fn$;

COMMENT ON FUNCTION public.get_contract_permission_sync_status() IS
  '合同权限三张表的同步水位（最大 updated_at / 行数 / 距今天数）。已登录可读';

-- ============================================================================
-- 第 9 段：refresh_contract_permission_cache
--   调用点：src/services/ContractPermissionService.ts:219（只取 error，忽略返回值）
--   说明：本仓库的合同权限是实时查表实现，没有单独的物化/缓存表，
--         因此本函数不「重算缓存」，只发 NOTIFY 让实时订阅端（前端
--         postgres_changes 通道之外的监听者）自行失效，并刷新 PostgREST
--         schema cache。保留该 RPC 是为了不破坏前端调用契约。
-- ============================================================================
CREATE OR REPLACE FUNCTION public.refresh_contract_permission_cache()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $fn$
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION '权限不足：未登录' USING ERRCODE = '42501';
    END IF;

    PERFORM pg_notify('contract_permission_cache_refresh', json_build_object(
        'requested_by', auth.uid(),
        'at', now()
    )::text);
    NOTIFY pgrst, 'reload schema';
END;
$fn$;

COMMENT ON FUNCTION public.refresh_contract_permission_cache() IS
  '合同权限无独立缓存表：仅发 NOTIFY(contract_permission_cache_refresh) + 刷新 PostgREST schema cache，供前端保持调用契约';

-- ============================================================================
-- 第 10 段：伙伴端主题（partner_get_theme / partner_set_theme）
--   调用点：src/partner/App.tsx:100、src/partner/pages/Profile.tsx:94
--   存储：partner_settings（按合作方主体共享，符合前端文案
--        「该企业下所有账号下次登录生效」）
--   主题取值：default | teal | indigo | amber | rose（src/partner/theme.ts:1）
-- ============================================================================
CREATE TABLE IF NOT EXISTS public.partner_settings (
    partner_id uuid PRIMARY KEY,
    theme text NOT NULL DEFAULT 'default',
    updated_at timestamptz NOT NULL DEFAULT now(),
    CONSTRAINT partner_settings_theme_chk
        CHECK (theme IN ('default', 'teal', 'indigo', 'amber', 'rose'))
);

COMMENT ON TABLE public.partner_settings IS
  '合作方门户级设置（当前仅主题）。按 partner_id 一行；无行视为默认主题';
COMMENT ON COLUMN public.partner_settings.theme IS
  '主题键：default/teal/indigo/amber/rose，来自 src/partner/theme.ts ThemeKey';

ALTER TABLE public.partner_settings ENABLE ROW LEVEL SECURITY;
-- 不建策略：直接读写一律拒绝；仅通过下方 SECURITY DEFINER 函数访问
REVOKE ALL ON TABLE public.partner_settings FROM anon, authenticated;
GRANT ALL ON TABLE public.partner_settings TO service_role;

-- 合作方主体解析：优先 user_partners 映射（多账号共享），
-- 该表在生产库可能尚未部署，故先探测存在性
CREATE OR REPLACE FUNCTION public.partner_current_partner_id()
RETURNS uuid
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
STABLE
AS $fn$
DECLARE
    v_uid uuid := auth.uid();
    v_partner_id uuid;
BEGIN
    IF v_uid IS NULL THEN
        RETURN NULL;
    END IF;

    IF to_regclass('public.user_partners') IS NOT NULL THEN
        EXECUTE 'SELECT up.partner_id FROM public.user_partners up
                  WHERE up.user_id = $1
                  ORDER BY up.is_primary DESC, up.created_at ASC
                  LIMIT 1'
          INTO v_partner_id USING v_uid;
    END IF;

    IF v_partner_id IS NULL THEN
        SELECT p.id INTO v_partner_id
        FROM public.partners p
        WHERE p.user_id = v_uid
        ORDER BY p.created_at ASC
        LIMIT 1;
    END IF;

    RETURN v_partner_id;
END;
$fn$;

COMMENT ON FUNCTION public.partner_current_partner_id() IS
  '解析当前登录用户所属合作方主体：优先 user_partners（is_primary 优先），回退 partners.user_id';

CREATE OR REPLACE FUNCTION public.partner_get_theme()
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
STABLE
AS $fn$
DECLARE
    v_partner_id uuid;
    v_theme text;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION '权限不足：未登录' USING ERRCODE = '42501';
    END IF;

    v_partner_id := public.partner_current_partner_id();
    IF v_partner_id IS NULL THEN
        -- 未绑定合作方：返回默认主题，前端 isThemeKey 校验后照常应用
        RETURN 'default';
    END IF;

    SELECT ps.theme INTO v_theme
    FROM public.partner_settings ps
    WHERE ps.partner_id = v_partner_id;

    RETURN COALESCE(v_theme, 'default');
END;
$fn$;

COMMENT ON FUNCTION public.partner_get_theme() IS
  '取当前用户所属企业的门户主题；无配置返回 default';

-- 注意：生产库已存在 partner_set_theme(text) RETURNS jsonb。
-- CREATE OR REPLACE 不允许改返回类型，若此处写 void 会在真库直接报
--   ERROR: cannot change return type of existing function
-- 前端 src/partner/pages/Profile.tsx:94 只解构 error、不使用返回值，
-- 故保持 jsonb 签名（无需 DROP，兼容全新库与现网库）。
CREATE OR REPLACE FUNCTION public.partner_set_theme(p_theme text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, auth
AS $fn$
DECLARE
    v_partner_id uuid;
BEGIN
    IF auth.uid() IS NULL THEN
        RAISE EXCEPTION '权限不足：未登录' USING ERRCODE = '42501';
    END IF;

    IF p_theme IS NULL OR p_theme NOT IN ('default', 'teal', 'indigo', 'amber', 'rose') THEN
        RAISE EXCEPTION '参数错误：非法主题 %', p_theme USING ERRCODE = '22023';
    END IF;

    v_partner_id := public.partner_current_partner_id();
    IF v_partner_id IS NULL THEN
        RAISE EXCEPTION '权限不足：当前账号未绑定合作方主体' USING ERRCODE = '42501';
    END IF;

    INSERT INTO public.partner_settings (partner_id, theme, updated_at)
    VALUES (v_partner_id, p_theme, now())
    ON CONFLICT (partner_id)
    DO UPDATE SET theme = EXCLUDED.theme, updated_at = now();

    RETURN jsonb_build_object('ok', true, 'theme', p_theme);
END;
$fn$;

COMMENT ON FUNCTION public.partner_set_theme(text) IS
  '设置当前用户所属企业的门户主题（写 partner_settings）。仅已绑定合作方的账号可调用';

-- ============================================================================
-- 第 11 段：授权（先收回再授予，幂等）
-- ============================================================================
REVOKE ALL ON FUNCTION public.contract_is_internal_caller() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.has_contract_permission(uuid, uuid, text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_contract_permissions(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_contract_category_permission_templates(text) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.update_contract_permission(uuid, text, timestamptz, text, boolean) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.delete_contract_permission(uuid) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.set_contract_owner_permission(uuid, uuid, text[]) FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.get_contract_permission_sync_status() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.refresh_contract_permission_cache() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.partner_current_partner_id() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.partner_get_theme() FROM PUBLIC, anon;
REVOKE ALL ON FUNCTION public.partner_set_theme(text) FROM PUBLIC, anon;

GRANT EXECUTE ON FUNCTION public.has_contract_permission(uuid, uuid, text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_contract_permissions(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_contract_category_permission_templates(text) TO authenticated;
GRANT EXECUTE ON FUNCTION public.update_contract_permission(uuid, text, timestamptz, text, boolean) TO authenticated;
GRANT EXECUTE ON FUNCTION public.delete_contract_permission(uuid) TO authenticated;
GRANT EXECUTE ON FUNCTION public.set_contract_owner_permission(uuid, uuid, text[]) TO authenticated;
GRANT EXECUTE ON FUNCTION public.get_contract_permission_sync_status() TO authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_contract_permission_cache() TO authenticated;
GRANT EXECUTE ON FUNCTION public.partner_get_theme() TO authenticated;
GRANT EXECUTE ON FUNCTION public.partner_set_theme(text) TO authenticated;

-- ============================================================================
-- 第 12 段：落地断言 —— 任一函数缺失即失败（防止「迁移成功但函数没建」）
-- ============================================================================
DO $assert$
DECLARE
    v_missing text;
BEGIN
    SELECT string_agg(x.n, ', ' ORDER BY x.n) INTO v_missing
    FROM (VALUES
        ('has_contract_permission'),
        ('get_contract_permissions'),
        ('get_contract_category_permission_templates'),
        ('update_contract_permission'),
        ('delete_contract_permission'),
        ('set_contract_owner_permission'),
        ('get_contract_permission_sync_status'),
        ('refresh_contract_permission_cache'),
        ('partner_get_theme'),
        ('partner_set_theme'),
        ('partner_current_partner_id'),
        ('contract_is_internal_caller')
    ) AS x(n)
    WHERE NOT EXISTS (
        SELECT 1 FROM pg_proc p
        JOIN pg_namespace ns ON ns.oid = p.pronamespace
        WHERE ns.nspname = 'public' AND p.proname = x.n
    );

    IF v_missing IS NOT NULL THEN
        RAISE EXCEPTION '20261214_p0_rpc_backfill 失败：以下函数未创建 → %', v_missing;
    END IF;
END;
$assert$;
