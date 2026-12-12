-- ============================================================================
-- F3 / F4：作废并删除申请单函数
--  F3 void_and_delete_invoice_requests_1126
--     - 原实现不校验状态：已收款/已合并/已作废的申请单也会被直接删除
--     - 现只允许 status IN ('Pending','Approved') 且未收款（total_received_amount / received_amount 均为 0）
--     - status='Merged' 的原申请单排除（运单已归属合并单）
--     - 申请单行 FOR UPDATE；DELETE 带状态条件并校验 ROW_COUNT
--  F4 void_and_delete_payment_requests_1126
--     - 申请单行 FOR UPDATE；DELETE 带 AND status IN ('Pending','Approved')
--     - status='Merged' 的原申请单排除
--     - 只回滚"成本行仍指向本申请单"的运单，不再按 logistics_record_ids 整批回滚
-- 签名不变。
-- ============================================================================
BEGIN;

CREATE OR REPLACE FUNCTION public.void_and_delete_invoice_requests_1126(p_request_ids uuid[])
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_request_id UUID;
    v_request record;
    v_logistics_record_ids UUID[];
    v_all_logistics_ids UUID[] := '{}';
    v_deleted_request_ids UUID[] := '{}';
    v_deleted_count INTEGER := 0;
    v_skipped_count INTEGER := 0;
    v_skipped_requests UUID[] := '{}';
    v_partner_costs_count INTEGER := 0;
    v_logistics_records_count INTEGER := 0;
    v_rows INTEGER;
BEGIN
    IF NOT public.has_function_permission('finance.void_invoice') THEN
        RAISE EXCEPTION '权限不足：您没有作废开票申请单的权限。请联系管理员在权限管理中分配 "finance.void_invoice" 权限。';
    END IF;

    FOREACH v_request_id IN ARRAY p_request_ids
    LOOP
        -- 锁定申请单行
        SELECT * INTO v_request
        FROM public.invoice_requests
        WHERE id = v_request_id
        FOR UPDATE;

        -- 不存在、状态不符（含 Merged）、已有收款的申请单一律跳过
        IF NOT FOUND
           OR v_request.status NOT IN ('Pending', 'Approved')
           OR COALESCE(v_request.total_received_amount, 0) <> 0
           OR COALESCE(v_request.received_amount, 0) <> 0 THEN
            v_skipped_count := v_skipped_count + 1;
            v_skipped_requests := array_append(v_skipped_requests, v_request_id);
            CONTINUE;
        END IF;

        SELECT array_agg(DISTINCT logistics_record_id)
        INTO v_logistics_record_ids
        FROM public.invoice_request_details
        WHERE invoice_request_id = v_request_id;

        IF v_logistics_record_ids IS NOT NULL THEN
            v_all_logistics_ids := v_all_logistics_ids || v_logistics_record_ids;
        END IF;

        -- 回滚仍指向本申请单的合作方成本
        UPDATE public.logistics_partner_costs
        SET
            invoice_status = 'Uninvoiced',
            invoice_request_id = NULL,
            invoice_applied_at = NULL
        WHERE invoice_request_id = v_request_id
          AND invoice_status IN ('Processing', 'Approved');

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        v_partner_costs_count := v_partner_costs_count + v_rows;

        DELETE FROM public.invoice_request_details
        WHERE invoice_request_id = v_request_id;

        -- 带状态条件的删除，并校验行数
        DELETE FROM public.invoice_requests
        WHERE id = v_request_id
          AND status IN ('Pending', 'Approved')
          AND COALESCE(total_received_amount, 0) = 0;

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        IF v_rows = 0 THEN
            RAISE EXCEPTION '开票申请单 % 的状态已变化，删除已中止', v_request_id;
        END IF;

        v_deleted_request_ids := array_append(v_deleted_request_ids, v_request_id);
        v_deleted_count := v_deleted_count + 1;
    END LOOP;

    -- 只回滚"仍指向已删除申请单"的运单
    IF array_length(v_deleted_request_ids, 1) > 0 THEN
        UPDATE public.logistics_records
        SET
            invoice_status = 'Uninvoiced',
            invoice_request_id = NULL,
            invoice_applied_at = NULL,
            invoice_completed_at = NULL,
            invoice_number = NULL
        WHERE id = ANY(v_all_logistics_ids)
          AND invoice_request_id = ANY(v_deleted_request_ids)
          AND invoice_status IN ('Processing', 'Approved');

        GET DIAGNOSTICS v_logistics_records_count = ROW_COUNT;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'message', CASE
            WHEN v_deleted_count = 0 THEN format('没有可删除的开票申请单（仅待审核/已审批且未收款的可删除），已跳过 %s 个', v_skipped_count)
            ELSE format('已删除 %s 个开票申请单，%s 条运单状态已回滚为未开票，跳过 %s 个', v_deleted_count, v_logistics_records_count, v_skipped_count)
        END,
        'deleted_requests', v_deleted_count,
        'skipped_count', v_skipped_count,
        'skipped_requests', v_skipped_requests,
        'affected_partner_costs', v_partner_costs_count,
        'affected_logistics_records', v_logistics_records_count
    );

EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object(
        'success', false,
        'message', '删除开票申请单失败: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.void_and_delete_payment_requests_1126(p_request_ids text[])
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_request_id TEXT;
    v_request record;
    v_owned_record_ids UUID[];
    v_all_owned_ids UUID[] := '{}';
    v_deleted_count INTEGER := 0;
    v_skipped_paid_count INTEGER := 0;
    v_skipped_merged_count INTEGER := 0;
    v_skipped_other_count INTEGER := 0;
    v_skipped_requests TEXT[] := '{}';
    v_partner_costs_count INTEGER := 0;
    v_logistics_records_count INTEGER := 0;
    v_rows INTEGER;
BEGIN
    IF NOT public.has_function_permission('finance.void_payment') THEN
        RAISE EXCEPTION '权限不足：您没有作废付款申请单的权限。请联系管理员在权限管理中分配 "finance.void_payment" 权限。';
    END IF;

    FOREACH v_request_id IN ARRAY p_request_ids
    LOOP
        -- 锁定申请单行
        SELECT * INTO v_request
        FROM public.payment_requests
        WHERE request_id = v_request_id
        FOR UPDATE;

        IF NOT FOUND THEN
            CONTINUE;
        END IF;

        -- 已付款：跳过（保持原返回键 skipped_paid）
        IF v_request.status = 'Paid' THEN
            v_skipped_paid_count := v_skipped_paid_count + 1;
            v_skipped_requests := array_append(v_skipped_requests, v_request_id);
            CONTINUE;
        END IF;

        -- 被合并的原申请单：运单已归属合并单，排除
        IF v_request.status = 'Merged' THEN
            v_skipped_merged_count := v_skipped_merged_count + 1;
            v_skipped_requests := array_append(v_skipped_requests, v_request_id);
            CONTINUE;
        END IF;

        -- 仅允许待审核 / 已审批
        IF v_request.status NOT IN ('Pending', 'Approved') THEN
            v_skipped_other_count := v_skipped_other_count + 1;
            v_skipped_requests := array_append(v_skipped_requests, v_request_id);
            CONTINUE;
        END IF;

        -- 只取"成本行仍指向本申请单"的运单（外加运单表自身指针仍指向本申请单的）
        SELECT array_agg(DISTINCT rid) INTO v_owned_record_ids
        FROM (
            SELECT logistics_record_id AS rid
            FROM public.logistics_partner_costs
            WHERE payment_request_id = v_request.id
            UNION
            SELECT id AS rid
            FROM public.logistics_records
            WHERE payment_request_id = v_request.id
        ) s;

        IF v_owned_record_ids IS NOT NULL AND array_length(v_owned_record_ids, 1) > 0 THEN
            v_all_owned_ids := v_all_owned_ids || v_owned_record_ids;

            UPDATE public.logistics_partner_costs
            SET
                payment_status = 'Unpaid',
                payment_request_id = NULL,
                payment_applied_at = NULL
            WHERE payment_request_id = v_request.id
              AND payment_status IN ('Processing', 'Approved');

            GET DIAGNOSTICS v_rows = ROW_COUNT;
            v_partner_costs_count := v_partner_costs_count + v_rows;
        END IF;

        DELETE FROM public.payment_items
        WHERE payment_request_id = v_request.id;

        -- 带状态条件的删除，并校验行数
        DELETE FROM public.payment_requests
        WHERE request_id = v_request_id
          AND status IN ('Pending', 'Approved');

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        IF v_rows = 0 THEN
            RAISE EXCEPTION '付款申请单 % 的状态已变化，删除已中止', v_request_id;
        END IF;

        v_deleted_count := v_deleted_count + 1;
    END LOOP;

    -- 只回滚上面筛出的运单
    IF array_length(v_all_owned_ids, 1) > 0 THEN
        UPDATE public.logistics_records
        SET
            payment_status = 'Unpaid',
            payment_request_id = NULL,
            payment_applied_at = NULL
        WHERE id = ANY(v_all_owned_ids)
          AND payment_status IN ('Processing', 'Approved');

        GET DIAGNOSTICS v_logistics_records_count = ROW_COUNT;
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'message', CASE
            WHEN v_deleted_count = 0 THEN format('没有可删除的付款申请单，跳过 %s 个', v_skipped_paid_count + v_skipped_merged_count + v_skipped_other_count)
            ELSE format('已删除 %s 个付款申请单，%s 条运单状态已回滚为未付款，跳过 %s 个', v_deleted_count, v_logistics_records_count, v_skipped_paid_count + v_skipped_merged_count + v_skipped_other_count)
        END,
        'deleted_requests', v_deleted_count,
        'skipped_paid', v_skipped_paid_count,
        'skipped_merged', v_skipped_merged_count,
        'skipped_other', v_skipped_other_count,
        'skipped_count', v_skipped_paid_count + v_skipped_merged_count + v_skipped_other_count,
        'skipped_requests', v_skipped_requests,
        'affected_partner_costs', v_partner_costs_count,
        'affected_logistics_records', v_logistics_records_count
    );

EXCEPTION WHEN OTHERS THEN
    RETURN jsonb_build_object(
        'success', false,
        'message', '删除付款申请单失败: ' || SQLERRM
    );
END;
$function$;

COMMIT;
