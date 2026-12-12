-- ============================================================================
-- F1：新建前端实际调用的 4 个收款函数（_1120）
--   receive_invoice_payment_1120    以线上 receive_invoice_payment_1114 为底，
--                                   修正：invoice_receipt_records 只有 receipt_amount 列（原写 received_amount 会报错）
--   refund_invoice_receipt_1120     以线上 refund_invoice_receipt_1114 为底
--   reconcile_invoice_receipt_1120  以线上 reconcile_invoice_receipt_1114 为底
--   get_receipt_records_1120        以线上 get_receipt_records_1114 为底，签名改为前端传参（含起止日期）
-- 共同约束：权限校验沿用 has_function_permission；申请单行 FOR UPDATE；金额 numeric 比较；
--           失败统一返回 success=false + message（异常块回滚，不半途提交）。
-- 前端传参（src/pages/PaymentInvoice.tsx、src/pages/mobile/shipper/MobileShipperSubmitReceipt.tsx）：
--   receive:    p_request_number, p_receipt_number, p_receipt_bank, p_received_amount, p_receipt_images, p_notes
--   refund:     p_request_number, p_refund_amount, p_refund_reason, p_receipt_record_id
--   reconcile:  p_request_number, p_reconciliation_status, p_reconciliation_notes
--   records:    p_request_number, p_start_date, p_end_date, p_page_number, p_page_size
-- ============================================================================
BEGIN;

CREATE OR REPLACE FUNCTION public.receive_invoice_payment_1120(
    p_request_number text,
    p_receipt_number text DEFAULT NULL::text,
    p_receipt_bank text DEFAULT NULL::text,
    p_received_amount numeric DEFAULT 0,
    p_receipt_images text[] DEFAULT NULL::text[],
    p_notes text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_request record;
    v_record_ids UUID[];
    v_updated_count INTEGER := 0;
    v_user_id UUID;
    v_old_received NUMERIC := 0;
    v_total_received NUMERIC := 0;
    v_remaining_amount NUMERIC := 0;
    v_receipt_record_id UUID;
    v_is_full_payment BOOLEAN := false;
    v_balance_result JSONB;
BEGIN
    BEGIN
        IF NOT public.has_function_permission('finance.receive_payment') THEN
            RAISE EXCEPTION '权限不足：您没有财务收款权限。需要 finance.receive_payment 权限';
        END IF;

        v_user_id := auth.uid();
        IF v_user_id IS NULL THEN
            RAISE EXCEPTION '用户未登录';
        END IF;

        IF p_request_number IS NULL OR p_received_amount IS NULL OR p_received_amount <= 0 THEN
            RAISE EXCEPTION '收款金额必须大于0';
        END IF;

        -- 锁定申请单行，防止并发重复收款
        SELECT * INTO v_request
        FROM public.invoice_requests
        WHERE request_number = p_request_number
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION '开票申请不存在: %', p_request_number;
        END IF;

        IF v_request.is_voided THEN
            RAISE EXCEPTION '该开票申请单已作废，不能收款';
        END IF;

        -- 只能对已开票或已有收款的申请单进行收款
        IF v_request.status <> 'Completed' AND v_request.status <> 'Received' THEN
            RAISE EXCEPTION '只能对已开票或部分收款的申请单进行收款，当前状态: %', v_request.status;
        END IF;

        v_old_received := COALESCE(v_request.total_received_amount, 0);
        v_remaining_amount := COALESCE(v_request.total_amount, 0) - v_old_received;

        -- 收款额不能超过未收款额
        IF p_received_amount > v_remaining_amount THEN
            RAISE EXCEPTION '收款金额 % 超过未收款金额 %', p_received_amount, v_remaining_amount;
        END IF;

        v_total_received := v_old_received + p_received_amount;
        v_is_full_payment := (v_total_received >= COALESCE(v_request.total_amount, 0));

        -- 插入收款记录（表里是 receipt_amount 列）
        INSERT INTO public.invoice_receipt_records (
            invoice_request_id,
            receipt_number,
            receipt_bank,
            receipt_amount,
            receipt_images,
            receipt_date,
            received_by,
            notes
        ) VALUES (
            v_request.id,
            p_receipt_number,
            p_receipt_bank,
            p_received_amount,
            COALESCE(p_receipt_images, '{}'::text[]),
            NOW(),
            v_user_id,
            p_notes
        ) RETURNING id INTO v_receipt_record_id;

        -- 更新申请单累计收款（锁内再带条件，双保险）
        UPDATE public.invoice_requests
        SET
            total_received_amount = v_total_received,
            received_amount = v_total_received,
            receipt_number = COALESCE(p_receipt_number, receipt_number),
            receipt_bank = COALESCE(p_receipt_bank, receipt_bank),
            received_at = NOW(),
            received_by = v_user_id,
            status = CASE WHEN v_is_full_payment THEN 'Received' ELSE status END
        WHERE id = v_request.id
          AND COALESCE(total_received_amount, 0) = v_old_received;

        IF NOT FOUND THEN
            RAISE EXCEPTION '申请单收款金额已被他人修改，请刷新后重试';
        END IF;

        -- 全额收款后，关联运单的收款状态才置为已收款（部分收款不逐单分摊，保持未收款）
        IF v_is_full_payment THEN
            UPDATE public.logistics_records
            SET receipt_status = 'Received'
            WHERE id IN (
                    SELECT logistics_record_id
                    FROM public.invoice_request_details
                    WHERE invoice_request_id = v_request.id
                )
              AND receipt_status <> 'Received';

            GET DIAGNOSTICS v_updated_count = ROW_COUNT;
        END IF;

        -- 充值开票合作方余额
        v_balance_result := public.update_partner_balance(
            p_partner_id := v_request.invoicing_partner_id,
            p_amount := p_received_amount,
            p_transaction_type := 'recharge',
            p_transaction_category := 'invoice_receipt',
            p_reference_type := 'invoice_receipt',
            p_reference_id := v_request.id,
            p_reference_number := p_request_number,
            p_description := format('财务收款：申请单 %s，收款金额 %s 元', p_request_number, p_received_amount)
        );
        IF COALESCE(v_balance_result->>'success', 'false')::boolean <> TRUE THEN
            RAISE EXCEPTION '合作方余额更新失败，收款已取消';
        END IF;

        RETURN jsonb_build_object(
            'success', true,
            'message', CASE
                WHEN v_is_full_payment THEN '收款成功！已全额收款，申请单状态已更新为"已收款"'
                ELSE format('收款成功！已收款 %s 元，剩余 %s 元', p_received_amount, v_remaining_amount - p_received_amount)
            END,
            'receipt_record_id', v_receipt_record_id,
            'total_received_amount', v_total_received,
            'total_received', v_total_received,
            'remaining_amount', v_remaining_amount - p_received_amount,
            'is_full_payment', v_is_full_payment,
            'updated_count', v_updated_count,
            'updated_waybill_count', v_updated_count
        );
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('success', false, 'message', '收款失败: ' || SQLERRM);
    END;
END;
$function$;

COMMENT ON FUNCTION public.receive_invoice_payment_1120 IS '登记开票申请单收款，支持部分/多次收款；权限 finance.receive_payment；参数与前端 PaymentInvoice 一致';

CREATE OR REPLACE FUNCTION public.refund_invoice_receipt_1120(
    p_request_number text,
    p_refund_amount numeric DEFAULT 0,
    p_refund_reason text DEFAULT NULL::text,
    p_receipt_record_id uuid DEFAULT NULL::uuid
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_request record;
    v_user_id UUID;
    v_current_received NUMERIC;
    v_new_received NUMERIC;
    v_refund_record_id UUID;
    v_rec_amount NUMERIC := 0;
    v_rec_refunded NUMERIC := 0;
    v_balance_result JSONB;
BEGIN
    BEGIN
        IF NOT public.has_function_permission('finance.refund_receipt') THEN
            RAISE EXCEPTION '权限不足：您没有退款权限。需要 finance.refund_receipt 权限';
        END IF;

        v_user_id := auth.uid();
        IF v_user_id IS NULL THEN
            RAISE EXCEPTION '用户未登录';
        END IF;

        SELECT * INTO v_request
        FROM public.invoice_requests
        WHERE request_number = p_request_number
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION '开票申请不存在: %', p_request_number;
        END IF;

        v_current_received := COALESCE(v_request.total_received_amount, 0);

        IF v_current_received <= 0 THEN
            RAISE EXCEPTION '该申请单没有收款记录，无法退款';
        END IF;

        IF p_refund_amount IS NULL OR p_refund_amount <= 0 THEN
            RAISE EXCEPTION '退款金额必须大于0';
        END IF;

        -- 退款额不能超过已收款额
        IF p_refund_amount > v_current_received THEN
            RAISE EXCEPTION '退款金额不能超过已收款金额。已收款：¥%，退款金额：¥%', v_current_received, p_refund_amount;
        END IF;

        -- 指定了收款记录时：必须属于本申请单，且不超过该记录可退金额
        IF p_receipt_record_id IS NOT NULL THEN
            SELECT receipt_amount, COALESCE(refund_amount, 0)
            INTO v_rec_amount, v_rec_refunded
            FROM public.invoice_receipt_records
            WHERE id = p_receipt_record_id
              AND invoice_request_id = v_request.id
            FOR UPDATE;

            IF NOT FOUND THEN
                RAISE EXCEPTION '收款记录不存在或不属于该申请单';
            END IF;

            IF p_refund_amount > v_rec_amount - v_rec_refunded THEN
                RAISE EXCEPTION '退款金额超过该收款记录可退金额。可退：¥%', v_rec_amount - v_rec_refunded;
            END IF;
        END IF;

        v_new_received := v_current_received - p_refund_amount;

        -- 退款记录（负数）
        INSERT INTO public.invoice_receipt_records (
            invoice_request_id, receipt_number, receipt_bank, receipt_amount,
            receipt_images, receipt_date, received_by, notes
        ) VALUES (
            v_request.id,
            'REFUND-' || p_request_number,
            NULL,
            -p_refund_amount,
            '{}'::text[],
            NOW(),
            v_user_id,
            COALESCE(p_refund_reason, '退款')
        ) RETURNING id INTO v_refund_record_id;

        IF p_receipt_record_id IS NOT NULL THEN
            UPDATE public.invoice_receipt_records
            SET refund_amount = v_rec_refunded + p_refund_amount,
                refund_reason = COALESCE(p_refund_reason, '退款'),
                refund_date = NOW(),
                refunded_by = v_user_id,
                updated_at = NOW()
            WHERE id = p_receipt_record_id;
        END IF;

        -- 更新申请单累计收款和状态（条件更新 + 行数校验）
        UPDATE public.invoice_requests
        SET
            status = CASE WHEN v_new_received > 0 AND v_new_received >= COALESCE(total_amount, 0) THEN 'Received' ELSE 'Completed' END,
            total_received_amount = v_new_received,
            received_amount = v_new_received,
            updated_at = NOW()
        WHERE id = v_request.id
          AND COALESCE(total_received_amount, 0) = v_current_received;

        IF NOT FOUND THEN
            RAISE EXCEPTION '申请单收款金额已被他人修改，请刷新后重试';
        END IF;

        -- 全额退款后，运单收款状态回到未收款
        IF v_new_received = 0 THEN
            UPDATE public.logistics_records
            SET receipt_status = 'Unreceived',
                updated_at = NOW()
            WHERE id IN (
                    SELECT logistics_record_id
                    FROM public.invoice_request_details
                    WHERE invoice_request_id = v_request.id
                )
              AND receipt_status = 'Received';
        END IF;

        -- 扣减开票合作方余额
        v_balance_result := public.update_partner_balance(
            p_partner_id := v_request.invoicing_partner_id,
            p_amount := -p_refund_amount,
            p_transaction_type := 'deduct',
            p_transaction_category := 'refund',
            p_reference_type := 'invoice_receipt',
            p_reference_id := v_request.id,
            p_reference_number := p_request_number,
            p_description := format('开票退款：申请单 %s，退款金额 ¥%s，原因：%s', p_request_number, p_refund_amount, COALESCE(p_refund_reason, '退款'))
        );
        IF COALESCE(v_balance_result->>'success', 'false')::boolean <> TRUE THEN
            RAISE EXCEPTION '合作方余额更新失败，退款已取消';
        END IF;

        RETURN jsonb_build_object(
            'success', true,
            'message', format('退款成功，退款金额 ¥%s，剩余收款金额 ¥%s', p_refund_amount, v_new_received),
            'refund_amount', p_refund_amount,
            'total_received', v_new_received,
            'remaining_received', v_new_received,
            'remaining_amount', GREATEST(COALESCE(v_request.total_amount, 0) - v_new_received, 0),
            'refund_record_id', v_refund_record_id
        );
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('success', false, 'message', '退款失败: ' || SQLERRM);
    END;
END;
$function$;

COMMENT ON FUNCTION public.refund_invoice_receipt_1120 IS '开票申请单退款：扣减累计收款额并扣减开票合作方余额；权限 finance.refund_receipt';

CREATE OR REPLACE FUNCTION public.reconcile_invoice_receipt_1120(
    p_request_number text,
    p_reconciliation_status text DEFAULT 'Reconciled'::text,
    p_reconciliation_notes text DEFAULT NULL::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_request record;
    v_user_id UUID;
BEGIN
    BEGIN
        IF NOT public.has_function_permission('finance.reconcile_receipt') THEN
            RAISE EXCEPTION '权限不足：您没有对账权限。需要 finance.reconcile_receipt 权限';
        END IF;

        v_user_id := auth.uid();
        IF v_user_id IS NULL THEN
            RAISE EXCEPTION '用户未登录';
        END IF;

        SELECT * INTO v_request
        FROM public.invoice_requests
        WHERE request_number = p_request_number
        FOR UPDATE;

        IF NOT FOUND THEN
            RAISE EXCEPTION '开票申请不存在: %', p_request_number;
        END IF;

        IF p_reconciliation_status NOT IN ('Reconciled', 'Unreconciled', 'Exception') THEN
            RAISE EXCEPTION '对账状态无效: %。有效值：Reconciled, Unreconciled, Exception', p_reconciliation_status;
        END IF;

        UPDATE public.invoice_requests
        SET
            reconciliation_status = p_reconciliation_status,
            reconciliation_date = CASE WHEN p_reconciliation_status = 'Reconciled' THEN NOW() ELSE reconciliation_date END,
            reconciliation_by = CASE WHEN p_reconciliation_status = 'Reconciled' THEN v_user_id ELSE reconciliation_by END,
            reconciliation_notes = p_reconciliation_notes
        WHERE id = v_request.id;

        RETURN jsonb_build_object(
            'success', true,
            'message', format('对账成功！状态已更新为: %s', p_reconciliation_status)
        );
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('success', false, 'message', '对账失败: ' || SQLERRM);
    END;
END;
$function$;

COMMENT ON FUNCTION public.reconcile_invoice_receipt_1120 IS '开票申请单收款对账；权限 finance.reconcile_receipt';

CREATE OR REPLACE FUNCTION public.get_receipt_records_1120(
    p_request_number text DEFAULT NULL::text,
    p_start_date date DEFAULT NULL::date,
    p_end_date date DEFAULT NULL::date,
    p_page_number integer DEFAULT 1,
    p_page_size integer DEFAULT 50
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_request_id UUID;
    v_records JSONB;
    v_total_count INTEGER;
    v_offset INTEGER;
    v_page_number INTEGER := GREATEST(COALESCE(p_page_number, 1), 1);
    v_page_size INTEGER := LEAST(GREATEST(COALESCE(p_page_size, 50), 1), 500);
BEGIN
    BEGIN
        IF NOT public.has_function_permission('finance.view_receipt_records') THEN
            RAISE EXCEPTION '权限不足：您没有查看收款记录权限。需要 finance.view_receipt_records 权限';
        END IF;

        IF p_request_number IS NULL THEN
            RETURN jsonb_build_object('success', false, 'message', '必须提供申请单号');
        END IF;

        SELECT id INTO v_request_id
        FROM public.invoice_requests
        WHERE request_number = p_request_number;

        IF NOT FOUND THEN
            RETURN jsonb_build_object('success', false, 'message', '开票申请不存在');
        END IF;

        v_offset := (v_page_number - 1) * v_page_size;

        SELECT COUNT(*) INTO v_total_count
        FROM public.invoice_receipt_records irr
        WHERE irr.invoice_request_id = v_request_id
          AND (p_start_date IS NULL OR irr.receipt_date >= p_start_date::timestamp)
          AND (p_end_date IS NULL OR irr.receipt_date < (p_end_date + 1)::timestamp);

        SELECT jsonb_agg(
            jsonb_build_object(
                'id', irr.id,
                'receipt_number', irr.receipt_number,
                'receipt_bank', irr.receipt_bank,
                'receipt_amount', irr.receipt_amount,
                'refund_amount', COALESCE(irr.refund_amount, 0),
                'refund_reason', irr.refund_reason,
                'receipt_images', irr.receipt_images,
                'receipt_date', irr.receipt_date,
                'received_by', irr.received_by,
                'received_by_name', (SELECT full_name FROM public.profiles WHERE id = irr.received_by),
                'notes', irr.notes,
                'created_at', irr.created_at
            ) ORDER BY irr.receipt_date DESC, irr.created_at DESC
        ) INTO v_records
        FROM public.invoice_receipt_records irr
        WHERE irr.invoice_request_id = v_request_id
          AND (p_start_date IS NULL OR irr.receipt_date >= p_start_date::timestamp)
          AND (p_end_date IS NULL OR irr.receipt_date < (p_end_date + 1)::timestamp)
        LIMIT v_page_size OFFSET v_offset;

        RETURN jsonb_build_object(
            'success', true,
            'records', COALESCE(v_records, '[]'::jsonb),
            'total_count', v_total_count,
            'page_number', v_page_number,
            'page_size', v_page_size,
            'total_pages', CEIL(v_total_count::NUMERIC / v_page_size)
        );
    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('success', false, 'message', '查询收款记录失败: ' || SQLERRM);
    END;
END;
$function$;

COMMENT ON FUNCTION public.get_receipt_records_1120 IS '查询开票申请单收款记录（含退款记录，负数金额）；权限 finance.view_receipt_records';

COMMIT;
