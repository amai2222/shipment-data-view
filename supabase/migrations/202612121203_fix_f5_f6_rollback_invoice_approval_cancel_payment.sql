-- ============================================================================
-- F5：batch_rollback_invoice_approval_1126 取消审批时同步回退运单/合作方成本的发票状态
--     （approve_invoice_request_v2_1126 的逆操作：Approved -> Processing）
--     申请单行 FOR UPDATE；状态更新带 AND status='Approved' 并校验 ROW_COUNT
-- F6：void_payment_for_request_1126 与 cancel_payment_request_1126 结果统一
--     cancel_payment_request_1126 的实际做法：申请单 Paid -> Approved，
--       运单 Paid -> Approved，合作方成本 Paid -> Processing。
--     原void_payment_for_request_1126 把运单置 Unpaid，且引用了线上不存在的
--       cancel_payment_status_for_waybills / partner_payment_items（调用必报错）。现按 cancel 的做法重写。
--     两个函数均加申请单行 FOR UPDATE + 条件更新 + ROW_COUNT 校验。签名不变。
-- ============================================================================
BEGIN;

CREATE OR REPLACE FUNCTION public.batch_rollback_invoice_approval_1126(p_request_ids uuid[])
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_request_id UUID;
    v_status TEXT;
    v_rows INTEGER;
    v_rollback_count INTEGER := 0;
    v_failed_count INTEGER := 0;
    v_failed_requests UUID[] := '{}';
    v_not_approved_count INTEGER := 0;
    v_result JSONB;
BEGIN
    IF NOT public.has_function_permission('finance.rollback_invoice_approval') THEN
        RAISE EXCEPTION '权限不足：您没有批量取消审批开票申请的权限。请联系管理员在权限管理中分配 "finance.rollback_invoice_approval" 权限。';
    END IF;

    IF p_request_ids IS NULL OR array_length(p_request_ids, 1) = 0 THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', '未提供申请单ID'
        );
    END IF;

    FOREACH v_request_id IN ARRAY p_request_ids
    LOOP
        BEGIN
            -- 锁定申请单行并读取当前状态
            SELECT status INTO v_status
            FROM public.invoice_requests
            WHERE id = v_request_id
            FOR UPDATE;

            IF NOT FOUND THEN
                v_failed_count := v_failed_count + 1;
                v_failed_requests := array_append(v_failed_requests, v_request_id);
            ELSIF v_status <> 'Approved' THEN
                v_not_approved_count := v_not_approved_count + 1;
            ELSE
                -- 条件更新 + 行数校验
                UPDATE public.invoice_requests
                SET
                    status = 'Pending',
                    updated_at = NOW(),
                    remarks = COALESCE(remarks, '') || ' [批量取消审批]'
                WHERE id = v_request_id
                  AND status = 'Approved';

                GET DIAGNOSTICS v_rows = ROW_COUNT;
                IF v_rows = 0 THEN
                    RAISE EXCEPTION '申请单 % 已被他人处理', v_request_id;
                END IF;

                -- 运单开票状态回退：Approved -> Processing
                UPDATE public.logistics_records
                SET invoice_status = 'Processing'
                WHERE id IN (
                        SELECT logistics_record_id
                        FROM public.invoice_request_details
                        WHERE invoice_request_id = v_request_id
                    )
                  AND invoice_status = 'Approved';

                -- 合作方成本发票状态回退：Approved -> Processing
                UPDATE public.logistics_partner_costs
                SET invoice_status = 'Processing'
                WHERE invoice_request_id = v_request_id
                  AND invoice_status = 'Approved';

                v_rollback_count := v_rollback_count + 1;
            END IF;
        EXCEPTION WHEN OTHERS THEN
            v_failed_count := v_failed_count + 1;
            v_failed_requests := array_append(v_failed_requests, v_request_id);
            RAISE WARNING '回滚申请单 % 失败: %', v_request_id, SQLERRM;
        END;
    END LOOP;

    v_result := jsonb_build_object(
        'success', true,
        'rollback_count', v_rollback_count,
        'failed_count', v_failed_count,
        'not_approved_count', v_not_approved_count,
        'failed_requests', v_failed_requests,
        'message', format('批量取消审批完成：成功 %s 个，失败 %s 个，非已审批状态 %s 个',
                         v_rollback_count, v_failed_count, v_not_approved_count)
    );

    RETURN v_result;
END;
$function$;

CREATE OR REPLACE FUNCTION public.cancel_payment_request_1126(p_request_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_request record;
  v_record_ids UUID[];
  v_updated_count INTEGER := 0;
  v_rows INTEGER;
BEGIN
  IF NOT public.has_function_permission('finance.cancel_payment') THEN
    RAISE EXCEPTION '权限不足：您没有取消付款申请的权限。请联系管理员在权限管理中分配 "finance.cancel_payment" 权限。';
  END IF;

  -- 锁定申请单行
  SELECT * INTO v_request
  FROM public.payment_requests
  WHERE request_id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', '付款申请单不存在'
    );
  END IF;

  IF v_request.status <> 'Paid' THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', '只有已支付状态的申请单才能取消付款'
    );
  END IF;

  v_record_ids := v_request.logistics_record_ids;

  IF v_record_ids IS NULL OR array_length(v_record_ids, 1) = 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', '未找到关联的运单'
    );
  END IF;

  -- 申请单：Paid -> Approved（条件更新 + 行数校验）
  UPDATE public.payment_requests
  SET status = 'Approved',
      updated_at = NOW()
  WHERE id = v_request.id
    AND status = 'Paid';

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows = 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', '申请单状态已被他人修改，取消付款未执行'
    );
  END IF;

  -- 运单：Paid -> Approved
  UPDATE public.logistics_records
  SET
    payment_status = 'Approved',
    payment_completed_at = NULL
  WHERE id = ANY(v_record_ids)
    AND payment_status = 'Paid';

  GET DIAGNOSTICS v_updated_count = ROW_COUNT;

  -- 合作方成本：Paid -> Processing
  UPDATE public.logistics_partner_costs
  SET
    payment_status = 'Processing',
    payment_completed_at = NULL
  WHERE logistics_record_id = ANY(v_record_ids)
    AND payment_status = 'Paid';

  RETURN jsonb_build_object(
    'success', true,
    'message', format('取消付款成功，%s条运单状态已回退到"支付审核通过"', v_updated_count),
    'updated_count', v_updated_count
  );
END;
$function$;

CREATE OR REPLACE FUNCTION public.void_payment_for_request_1126(p_request_id text, p_cancel_reason text DEFAULT NULL::text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_request record;
    v_record_ids UUID[];
    v_rows INTEGER;
    v_waybill_count INTEGER := 0;
    v_partner_count INTEGER := 0;
    v_result JSONB;
BEGIN
    IF NOT public.has_function_permission('finance.void_payment') THEN
        RAISE EXCEPTION '权限不足：您没有取消付款的权限。请联系管理员在权限管理中分配 "finance.void_payment" 权限。';
    END IF;

    BEGIN
        -- 锁定申请单行
        SELECT * INTO v_request
        FROM public.payment_requests
        WHERE request_id = p_request_id
        FOR UPDATE;

        IF NOT FOUND THEN
            RETURN jsonb_build_object('success', false, 'message', format('付款申请单不存在: %s', p_request_id));
        END IF;

        IF v_request.status <> 'Paid' THEN
            RETURN jsonb_build_object('success', false, 'message', format('只有已付款的申请单可以取消付款，当前状态: %s', v_request.status));
        END IF;

        v_record_ids := v_request.logistics_record_ids;

        -- 申请单：Paid -> Approved（与 cancel_payment_request_1126 一致；条件更新 + 行数校验）
        UPDATE public.payment_requests
        SET
            status = 'Approved',
            updated_at = NOW(),
            notes = COALESCE(notes, '') || ' [付款已取消: ' || COALESCE(p_cancel_reason, '手动取消') || ']'
        WHERE id = v_request.id
          AND status = 'Paid';

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        IF v_rows = 0 THEN
            RETURN jsonb_build_object('success', false, 'message', '申请单状态已被他人修改，取消付款未执行');
        END IF;

        -- 运单：Paid -> Approved（与 cancel_payment_request_1126 一致）
        IF v_record_ids IS NOT NULL AND array_length(v_record_ids, 1) > 0 THEN
            UPDATE public.logistics_records
            SET
                payment_status = 'Approved',
                payment_completed_at = NULL
            WHERE id = ANY(v_record_ids)
              AND payment_status = 'Paid';

            GET DIAGNOSTICS v_waybill_count = ROW_COUNT;

            -- 合作方成本：Paid -> Processing
            UPDATE public.logistics_partner_costs
            SET
                payment_status = 'Processing',
                payment_completed_at = NULL,
                updated_at = NOW()
            WHERE logistics_record_id = ANY(v_record_ids)
              AND payment_status = 'Paid';

            GET DIAGNOSTICS v_partner_count = ROW_COUNT;
        END IF;

        v_result := jsonb_build_object(
            'success', true,
            'message', '付款已取消，申请单回退到"已审批"，运单状态回退到"支付审核通过"',
            'request_id', p_request_id,
            'waybill_count', v_waybill_count,
            'partner_item_count', v_partner_count,
            'partner_cost_count', v_partner_count,
            'cancel_reason', p_cancel_reason
        );

        RETURN v_result;
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('success', false, 'message', '取消付款失败: ' || SQLERRM);
    END;
END;
$function$;

COMMIT;
