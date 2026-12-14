-- ============================================================================
-- 202612141500_revoke_unguarded_legacy_rpc.sql
--
-- 目的：收缩「已登录用户可通过 PostgREST RPC 直达」的 SECURITY DEFINER 面。
--
-- 背景（生产库实测，2026-12-14）：
--   348 个 SECURITY DEFINER 函数中，312 个对 authenticated 可执行（可被
--   POST /rest/v1/rpc/<fn> 直接调用），其中 276 个函数体内有权限守卫，
--   36 个没有。这 36 个里大部分是「按当前用户自动定界」的安全函数
--   （get_my_* / accept_dispatch_order 走 get_current_driver_id()），
--   已核实无问题；但另有一批「旧版资金函数」既无守卫、又已被 _1126 新版
--   取代，属遗留死代码，却仍对 authenticated 开放执行权。
--
--   典型：pay_payment_request(p_request_id text) 函数体内没有任何权限校验，
--   任何持有效 JWT 的账号（含 driver）都能把已审批的付款申请改成 Paid，
--   并连带把 logistics_records / logistics_partner_costs 置为已支付。
--   与之对照，approve_payment_request 要求 finance.approve_payment 权限，
--   「审批要权限、付款不要权限」是不对称缺陷。
--
-- 修复策略：
--   这些旧函数在前端与 Edge Functions 中均 0 调用（前端统一走 _1126 新版，
--   该族 24 个函数全部带 is_internal_user / has_function_permission 守卫），
--   因此直接撤销 authenticated 的执行权，零功能影响。
--   保留 service_role 执行权，保证后台运维与 definer 内部调用不受影响
--   （SECURITY DEFINER 函数间的内部调用走所有者权限，不依赖此 GRANT）。
--
-- 回滚：docs/audit-2026-12-14/fix/acl-snapshot-before-revoke.txt 内附原 ACL，
--       执行 GRANT EXECUTE ON FUNCTION <签名> TO authenticated; 即可还原。
-- ============================================================================

DO $$
DECLARE
  v_targets text[] := ARRAY[
    'pay_payment_request',
    'rollback_payment_request_approval',
    'cancel_payment_request',
    'complete_invoice_request_v2',
    'cancel_invoice_request',
    'rollback_payment_status_for_waybills',
    'add_logistics_record_with_costs_v2',
    'recalculate_costs_for_chain_safe_1120',
    'sync_user_permissions_with_role',
    'sync_admin_permissions_smart',
    'auto_sync_admin_menu_permissions',
    'db_usage'
  ];
  r record;
  v_done int := 0;
BEGIN
  FOR r IN
    SELECT p.oid::regprocedure AS sig, p.proname
    FROM pg_proc p
    JOIN pg_namespace n ON n.oid = p.pronamespace
    WHERE n.nspname = 'public'
      AND p.proname = ANY (v_targets)
  LOOP
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM authenticated', r.sig);
    EXECUTE format('REVOKE EXECUTE ON FUNCTION %s FROM anon', r.sig);
    RAISE NOTICE 'revoked: %', r.sig;
    v_done := v_done + 1;
  END LOOP;
  RAISE NOTICE 'total revoked: %', v_done;
END $$;

-- ---------------------------------------------------------------------------
-- 自检：以下查询必须全部返回 false（authenticated 不再可执行）
-- ---------------------------------------------------------------------------
DO $$
DECLARE
  v_leak int;
BEGIN
  SELECT count(*) INTO v_leak
  FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public' AND p.proname = ANY (ARRAY[
    'pay_payment_request','rollback_payment_request_approval','cancel_payment_request',
    'complete_invoice_request_v2','cancel_invoice_request','rollback_payment_status_for_waybills',
    'add_logistics_record_with_costs_v2','recalculate_costs_for_chain_safe_1120',
    'sync_user_permissions_with_role','sync_admin_permissions_smart',
    'auto_sync_admin_menu_permissions','db_usage'
  ]) AND (has_function_privilege('authenticated', p.oid, 'EXECUTE')
       OR has_function_privilege('anon', p.oid, 'EXECUTE'));

  IF v_leak > 0 THEN
    RAISE EXCEPTION '自检失败：仍有 % 个旧版函数对 authenticated/anon 开放执行权', v_leak;
  END IF;
  RAISE NOTICE '自检通过：旧版函数的 authenticated/anon 执行权已全部回收';
END $$;
