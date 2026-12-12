-- ============================================================================
-- F15：void_and_delete_invoice_requests_1126 / void_invoice_request_1126
--     对 is_merged_request = true 的申请单（合并单本身）拒绝：success:false "该申请单为合并单，请先取消合并"
--     （void_and_delete 是整批函数：遇到合并单整批中止并回滚）
-- F16：batch_approve_payment_requests_1126：传入数组长度为 1 时备注不追加 ' [批量审批]'
-- 签名均不变。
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

        -- 合并单本身不能作废删除（运单已归属它）：整批中止并回滚
        IF FOUND AND v_request.is_merged_request THEN
            RAISE EXCEPTION '该申请单（%）为合并单，请先取消合并', v_request_id;
        END IF;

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

CREATE OR REPLACE FUNCTION public.void_invoice_request_1126(p_request_id uuid, p_void_reason text DEFAULT NULL::text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_request record;
    v_affected_count integer;
    v_logistics_record_ids uuid[];
    v_partner_costs_count integer;
    v_logistics_records_count integer;
BEGIN
    -- ✅ 使用统一权限系统检查权限（替代硬编码的 is_finance_or_admin_for_invoice()）
    -- 检查功能权限：finance.void_invoice
    IF NOT public.has_function_permission('finance.void_invoice') THEN
        RAISE EXCEPTION '权限不足：您没有作废开票申请单的权限。请联系管理员在权限管理中分配 "finance.void_invoice" 权限。';
    END IF;
    
    -- 获取申请单信息
    SELECT * INTO v_request
    FROM public.invoice_requests
    WHERE id = p_request_id;
    
    IF NOT FOUND THEN
        RAISE EXCEPTION '开票申请单不存在';
    END IF;
    
    -- 检查是否已经作废
    IF v_request.is_voided THEN
        RAISE EXCEPTION '该申请单已经作废';
    END IF;

    -- 合并单本身不能作废（运单已归属它）
    IF v_request.is_merged_request THEN
        RETURN json_build_object(
            'success', false,
            'message', '该申请单为合并单，请先取消合并'
        );
    END IF;

    -- 获取该申请单关联的所有运单ID
    SELECT array_agg(DISTINCT logistics_record_id)
    INTO v_logistics_record_ids
    FROM public.invoice_request_details
    WHERE invoice_request_id = p_request_id;
    
    -- 作废申请单
    UPDATE public.invoice_requests
    SET 
        is_voided = true,
        voided_at = NOW(),
        voided_by = auth.uid(),
        void_reason = p_void_reason,
        status = 'Voided'
    WHERE id = p_request_id;
    
    -- ✅ 回滚 logistics_partner_costs 状态
    UPDATE public.logistics_partner_costs
    SET 
        invoice_status = 'Uninvoiced',
        invoice_request_id = NULL,
        invoice_applied_at = NULL
    WHERE invoice_request_id = p_request_id;
    
    GET DIAGNOSTICS v_partner_costs_count = ROW_COUNT;
    
    -- ✅ 回滚 logistics_records 状态（这是主要的状态字段）
    IF v_logistics_record_ids IS NOT NULL AND array_length(v_logistics_record_ids, 1) > 0 THEN
        UPDATE public.logistics_records
        SET 
            invoice_status = 'Uninvoiced',
            invoice_request_id = NULL,
            invoice_applied_at = NULL
        WHERE id = ANY(v_logistics_record_ids);
        
        GET DIAGNOSTICS v_logistics_records_count = ROW_COUNT;
    END IF;
    
    -- 删除开票申请明细
    DELETE FROM public.invoice_request_details
    WHERE invoice_request_id = p_request_id;
    
    GET DIAGNOSTICS v_affected_count = ROW_COUNT;
    
    RETURN json_build_object(
        'success', true,
        'message', '开票申请单已作废，运单状态已回滚',
        'affected_details', v_affected_count,
        'affected_partner_costs', v_partner_costs_count,
        'affected_logistics_records', v_logistics_records_count
    );
    
EXCEPTION WHEN OTHERS THEN
    RETURN json_build_object(
        'success', false,
        'message', '作废开票申请单失败: ' || SQLERRM
    );
END;
$function$;


CREATE OR REPLACE FUNCTION public.batch_approve_payment_requests_1126(p_request_ids text[])
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_request_id TEXT;
    v_request record;
    v_record_ids UUID[];
    v_rows INTEGER;
    v_approved_count INTEGER := 0;
    v_failed_count INTEGER := 0;
    v_failed_requests TEXT[] := '{}';
    v_result JSONB;
    v_notified_count INTEGER := 0;
BEGIN
    IF NOT public.has_function_permission('finance.approve_payment') THEN
        RAISE EXCEPTION '权限不足：您没有批量审批付款申请的权限。请联系管理员在权限管理中分配 "finance.approve_payment" 权限。';
    END IF;

    FOREACH v_request_id IN ARRAY p_request_ids
    LOOP
        BEGIN
            -- 锁定申请单行并读取当前状态
            SELECT * INTO v_request
            FROM public.payment_requests
            WHERE request_id = v_request_id
            FOR UPDATE;

            IF NOT FOUND OR v_request.status <> 'Pending' THEN
                RAISE EXCEPTION '申请单不存在或不是待审核状态，可能已被他人处理';
            END IF;

            v_record_ids := v_request.logistics_record_ids;

            -- 条件更新 + 行数校验
            UPDATE public.payment_requests
            SET
                status = 'Approved',
                updated_at = NOW(),
                notes = CASE
                    -- 只传 1 个申请单时不追加"批量审批"备注
                    WHEN array_length(p_request_ids, 1) > 1 THEN COALESCE(notes, '') || ' [批量审批]'
                    ELSE notes
                END
            WHERE id = v_request.id
              AND status = 'Pending';

            GET DIAGNOSTICS v_rows = ROW_COUNT;
            IF v_rows = 0 THEN
                RAISE EXCEPTION '申请单已被他人处理';
            END IF;

            UPDATE public.logistics_records
            SET payment_status = 'Approved'
            WHERE id = ANY(v_record_ids)
              AND payment_status = 'Processing';

            IF v_record_ids IS NOT NULL AND array_length(v_record_ids, 1) > 0 THEN
                v_notified_count := v_notified_count + public.notify_drivers_on_payment_approval(v_request_id, v_record_ids);
            END IF;

            v_approved_count := v_approved_count + 1;
        EXCEPTION WHEN OTHERS THEN
            v_failed_count := v_failed_count + 1;
            v_failed_requests := array_append(v_failed_requests, v_request_id);
        END;
    END LOOP;

    v_result := jsonb_build_object(
        'success', true,
        'approved_count', v_approved_count,
        'failed_count', v_failed_count,
        'notified_count', v_notified_count,
        'message', format('已审批%s个申请单，失败%s个（状态不符或已被他人处理），已通知%s位司机', v_approved_count, v_failed_count, v_notified_count)
    );

    IF array_length(v_failed_requests, 1) > 0 THEN
        v_result := v_result || jsonb_build_object('failed_requests', v_failed_requests);
    END IF;

    RETURN v_result;
END;
$function$;

COMMIT;
