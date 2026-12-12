-- ============================================================================
-- F12：新增 update_invoice_request_status_1126
-- 背景：前端原先由登录用户直接 UPDATE invoice_requests，线上该表只有 SELECT 策略，
--       UPDATE 会被行级安全策略拒绝。改为通过本函数更新。
-- 规则：is_internal_user() 校验（不通过返回 success:false "权限不足"）；
--       p_status 仅允许 Pending / Approved / Completed；
--       申请单不存在返回 success:false；申请单行 FOR UPDATE；
--       只更新 status、remarks、updated_at（p_remarks 为 NULL 时不改备注）。
-- 授权：仅 authenticated、service_role（不给 anon / PUBLIC）。
-- ============================================================================
BEGIN;

CREATE OR REPLACE FUNCTION public.update_invoice_request_status_1126(
    p_request_id uuid,
    p_status text,
    p_remarks text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_request record;
    v_rows INTEGER;
BEGIN
    BEGIN
        IF NOT public.is_internal_user() THEN
            RETURN jsonb_build_object(
                'success', false,
                'message', '权限不足：仅内部用户可以修改开票申请单状态'
            );
        END IF;

        IF p_request_id IS NULL OR p_status IS NULL
           OR p_status NOT IN ('Pending', 'Approved', 'Completed') THEN
            RETURN jsonb_build_object(
                'success', false,
                'message', '状态无效，仅允许：Pending, Approved, Completed'
            );
        END IF;

        -- 锁定申请单行
        SELECT * INTO v_request
        FROM public.invoice_requests
        WHERE id = p_request_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RETURN jsonb_build_object(
                'success', false,
                'message', '开票申请单不存在'
            );
        END IF;

        -- 只更新 status / remarks / updated_at；p_remarks 为 NULL 时保留原备注
        UPDATE public.invoice_requests
        SET
            status = p_status,
            remarks = CASE WHEN p_remarks IS NULL THEN remarks ELSE p_remarks END,
            updated_at = NOW()
        WHERE id = p_request_id;

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        IF v_rows = 0 THEN
            RETURN jsonb_build_object(
                'success', false,
                'message', '申请单已被删除，更新未执行'
            );
        END IF;

        RETURN jsonb_build_object(
            'success', true,
            'message', format('开票申请单状态已更新为 %s', p_status),
            'request_id', p_request_id,
            'status', p_status
        );

    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', '更新开票申请单状态失败: ' || SQLERRM
        );
    END;
END;
$function$;

COMMENT ON FUNCTION public.update_invoice_request_status_1126(uuid, text, text) IS '更新开票申请单状态/备注（仅 status、remarks、updated_at）；权限 is_internal_user；状态仅 Pending/Approved/Completed';

REVOKE ALL ON FUNCTION public.update_invoice_request_status_1126(uuid, text, text) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.update_invoice_request_status_1126(uuid, text, text) FROM anon;
GRANT EXECUTE ON FUNCTION public.update_invoice_request_status_1126(uuid, text, text) TO authenticated, service_role;

COMMIT;
