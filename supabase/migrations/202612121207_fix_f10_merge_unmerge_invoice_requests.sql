-- ============================================================================
-- F10：merge_invoice_requests（开票合并）
--   - 补权限校验：finance.generate_invoice（与创建开票申请 save_invoice_request_1126 同一权限）
--   - 校验传入的申请单号全部存在（原实现只检查"存在的那些"的状态，不存在的被静默忽略）
--   - 同一运单只累加一次金额（按运单去重后再求和），明细复制与求和使用同一套去重规则
--   - 申请单行 FOR UPDATE；原单置 Merged 时带 AND status='Pending' 并校验 ROW_COUNT
--   - 合作方成本改指向合并单时，限定为仍指向本次被合并申请单的成本行
-- 签名不变。
-- ============================================================================
BEGIN;

CREATE OR REPLACE FUNCTION public.merge_invoice_requests(p_request_ids text[])
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth'
AS $function$
DECLARE
    v_new_request_number TEXT;
    v_new_request_uuid UUID;
    v_old_request_uuids UUID[];
    v_ids TEXT[];
    v_all_waybill_ids UUID[];
    v_total_amount NUMERIC;
    v_partner_id UUID;
    v_partner_name TEXT;
    v_partner_full_name TEXT;
    v_tax_number TEXT;
    v_company_address TEXT;
    v_bank_name TEXT;
    v_bank_account TEXT;
    v_invoicing_partner_id UUID;
    v_record_count INTEGER;
    v_cnt INTEGER;
    v_rows INTEGER;
    v_current_user_id UUID;
BEGIN
    v_current_user_id := auth.uid();
    IF v_current_user_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'message', '用户未登录');
    END IF;

    IF NOT public.has_function_permission('finance.generate_invoice') THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', '权限不足：您没有合并开票申请单的权限。需要 finance.generate_invoice 权限'
        );
    END IF;

    -- 验证1：至少2个申请单，且不能重复
    IF p_request_ids IS NULL OR array_length(p_request_ids, 1) < 2 THEN
        RETURN jsonb_build_object('success', false, 'message', '至少需要选择2个开票申请单');
    END IF;

    SELECT array_agg(DISTINCT x) INTO v_ids FROM unnest(p_request_ids) AS x;
    IF array_length(v_ids, 1) <> array_length(p_request_ids, 1) THEN
        RETURN jsonb_build_object('success', false, 'message', '申请单号存在重复，请刷新后重试');
    END IF;

    BEGIN
        -- 锁定全部原申请单
        PERFORM 1
        FROM public.invoice_requests
        WHERE request_number = ANY(v_ids)
        ORDER BY created_at, id
        FOR UPDATE;

        -- 验证2：所有申请单必须存在
        SELECT COUNT(*) INTO v_cnt FROM public.invoice_requests WHERE request_number = ANY(v_ids);
        IF v_cnt <> array_length(v_ids, 1) THEN
            RETURN jsonb_build_object('success', false, 'message', '部分开票申请单不存在，请刷新后重试');
        END IF;

        -- 验证3：所有申请单状态为"待审核"
        IF EXISTS (
            SELECT 1 FROM public.invoice_requests
            WHERE request_number = ANY(v_ids)
              AND status <> 'Pending'
        ) THEN
            RETURN jsonb_build_object('success', false, 'message', '只能合并"待审核"状态的申请单');
        END IF;

        -- 验证4：所有申请单必须是同一个合作方
        SELECT COUNT(DISTINCT partner_id) INTO v_record_count
        FROM public.invoice_requests
        WHERE request_number = ANY(v_ids);

        IF v_record_count > 1 THEN
            RETURN jsonb_build_object('success', false, 'message', '只能合并同一个合作方的申请单');
        END IF;

        -- 获取第一个申请单的合作方信息（因为都是同一个合作方）
        SELECT
            partner_id,
            partner_name,
            partner_full_name,
            tax_number,
            company_address,
            bank_name,
            bank_account,
            invoicing_partner_id
        INTO
            v_partner_id,
            v_partner_name,
            v_partner_full_name,
            v_tax_number,
            v_company_address,
            v_bank_name,
            v_bank_account,
            v_invoicing_partner_id
        FROM public.invoice_requests
        WHERE request_number = v_ids[1]
        LIMIT 1;

        SELECT array_agg(id) INTO v_old_request_uuids
        FROM public.invoice_requests
        WHERE request_number = ANY(v_ids);

        -- 收集所有运单ID + 计算总金额（同一运单只累加一次：先按运单去重，取最新一条明细的金额）
        SELECT
            array_agg(s.logistics_record_id),
            COALESCE(SUM(s.amount), 0),
            COUNT(*)
        INTO v_all_waybill_ids, v_total_amount, v_record_count
        FROM (
            SELECT DISTINCT ON (d.logistics_record_id)
                d.logistics_record_id,
                d.amount
            FROM public.invoice_request_details d
            WHERE d.invoice_request_id = ANY(v_old_request_uuids)
            ORDER BY d.logistics_record_id, d.created_at DESC NULLS LAST, d.id
        ) s;

        -- 生成新的合并申请单号
        v_new_request_number := public.generate_merged_invoice_request_number();

        -- 创建新的合并开票申请单
        INSERT INTO public.invoice_requests (
            request_number,
            partner_id,
            partner_name,
            partner_full_name,
            invoicing_partner_id,
            invoicing_partner_full_name,
            invoicing_partner_tax_number,
            invoicing_partner_company_address,
            invoicing_partner_bank_name,
            invoicing_partner_bank_account,
            tax_number,
            company_address,
            bank_name,
            bank_account,
            total_amount,
            record_count,
            status,
            created_by,
            created_at,
            merged_from_requests,
            is_merged_request,
            merged_count,
            remarks
        ) VALUES (
            v_new_request_number,
            v_partner_id,
            v_partner_name,
            v_partner_full_name,
            v_invoicing_partner_id,
            v_partner_full_name,  -- 使用相同的值
            v_tax_number,
            v_company_address,
            v_bank_name,
            v_bank_account,
            v_tax_number,
            v_company_address,
            v_bank_name,
            v_bank_account,
            v_total_amount,
            v_record_count,
            'Pending',  -- 新申请单状态为待审核
            v_current_user_id,
            NOW(),
            v_ids,  -- 原始申请单号数组
            true,
            array_length(v_ids, 1),
            '由' || array_length(v_ids, 1)::TEXT || '个申请单合并生成：' || array_to_string(v_ids, ', ')
        ) RETURNING id INTO v_new_request_uuid;

        -- 复制所有运单明细到新申请单（去重规则与求和一致）
        INSERT INTO public.invoice_request_details (
            invoice_request_id,
            logistics_record_id,
            amount
        )
        SELECT
            v_new_request_uuid,
            s.logistics_record_id,
            s.amount
        FROM (
            SELECT DISTINCT ON (d.logistics_record_id)
                d.logistics_record_id,
                d.amount
            FROM public.invoice_request_details d
            WHERE d.invoice_request_id = ANY(v_old_request_uuids)
            ORDER BY d.logistics_record_id, d.created_at DESC NULLS LAST, d.id
        ) s;

        -- 将原申请单状态改为"已合并"（条件更新 + 行数校验）
        UPDATE public.invoice_requests
        SET status = 'Merged',
            updated_at = NOW(),
            remarks = COALESCE(remarks || ' | ', '') || '已合并到: ' || v_new_request_number
        WHERE request_number = ANY(v_ids)
          AND status = 'Pending';

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        IF v_rows <> array_length(v_ids, 1) THEN
            RAISE EXCEPTION '部分申请单状态已变化，合并已中止';
        END IF;

        -- 更新运单：重新关联到新申请单
        UPDATE public.logistics_records
        SET invoice_request_id = v_new_request_uuid,
            invoice_status = 'Processing'  -- 重置为Processing状态
        WHERE id = ANY(v_all_waybill_ids);

        -- 更新合作方成本：重新关联到新申请单（仅限仍指向本次被合并申请单的成本行）
        UPDATE public.logistics_partner_costs
        SET invoice_request_id = v_new_request_uuid
        WHERE logistics_record_id = ANY(v_all_waybill_ids)
          AND partner_id = v_partner_id
          AND invoice_request_id = ANY(v_old_request_uuids);

        RETURN jsonb_build_object(
            'success', true,
            'message', '合并成功',
            'new_request_number', v_new_request_number,
            'merged_count', array_length(v_ids, 1),
            'total_amount', v_total_amount,
            'waybill_count', v_record_count,
            'merged_from', v_ids
        );

    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('success', false, 'message', '合并失败: ' || SQLERRM);
    END;
END;
$function$;

-- 配套修复：unmerge_invoice_request（merge_invoice_requests 的逆操作）
-- 原实现第 2 步"更新合作方成本"引用了上一条语句里的 CTE original_details，
-- 线上调用必报 "relation \"original_details\" does not exist"，导致开票合并后无法取消合并。
-- 修正为直接基于 invoice_request_details 子查询，且只回退仍指向合并申请单的成本行；
-- 同时锁定合并申请单行并补权限校验（与 merge_invoice_requests 一致）。签名不变。
CREATE OR REPLACE FUNCTION public.unmerge_invoice_request(p_merged_request_number text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth'
AS $function$
DECLARE
    v_merged_request RECORD;
    v_original_request_numbers TEXT[];
    v_waybill_ids UUID[];
    v_current_user_id UUID;
    v_restored_count INTEGER := 0;
    v_original_request RECORD;
    v_rows INTEGER;
BEGIN
    v_current_user_id := auth.uid();
    IF v_current_user_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'message', '用户未登录');
    END IF;

    IF NOT public.has_function_permission('finance.generate_invoice') THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', '权限不足：您没有取消合并开票申请单的权限。需要 finance.generate_invoice 权限'
        );
    END IF;

    BEGIN
        -- 锁定合并申请单
        SELECT * INTO v_merged_request
        FROM public.invoice_requests
        WHERE request_number = p_merged_request_number
          AND is_merged_request = true
        FOR UPDATE;

        IF NOT FOUND THEN
            RETURN jsonb_build_object(
                'success', false,
                'message', '申请单不存在或不是合并申请单'
            );
        END IF;

        -- 验证1：只能取消"待审核"状态的合并申请单
        IF v_merged_request.status != 'Pending' THEN
            RETURN jsonb_build_object(
                'success', false,
                'message', '只能取消"待审核"状态的合并申请单，当前状态：' || v_merged_request.status
            );
        END IF;

        v_original_request_numbers := v_merged_request.merged_from_requests;

        IF v_original_request_numbers IS NULL OR array_length(v_original_request_numbers, 1) = 0 THEN
            RETURN jsonb_build_object(
                'success', false,
                'message', '找不到原始申请单信息'
            );
        END IF;

        -- 验证2：原申请单必须都是"已合并"状态
        IF EXISTS (
            SELECT 1 FROM public.invoice_requests
            WHERE request_number = ANY(v_original_request_numbers)
              AND status != 'Merged'
        ) THEN
            RETURN jsonb_build_object(
                'success', false,
                'message', '部分原始申请单状态不是"已合并"，无法取消合并'
            );
        END IF;

        -- 获取合并申请单的所有运单ID
        SELECT array_agg(DISTINCT logistics_record_id)
        INTO v_waybill_ids
        FROM public.invoice_request_details
        WHERE invoice_request_id = v_merged_request.id;

        -- 步骤1：恢复原申请单状态为"待审核"（条件更新 + 行数校验）
        UPDATE public.invoice_requests
        SET status = 'Pending',
            updated_at = NOW(),
            remarks = COALESCE(
                CASE
                    WHEN remarks LIKE '%已合并到:%'
                    THEN regexp_replace(remarks, ' \| 已合并到:.*$', '')
                    ELSE remarks
                END,
                ''
            ) || ' | 已从' || p_merged_request_number || '取消合并'
        WHERE request_number = ANY(v_original_request_numbers)
          AND status = 'Merged';

        GET DIAGNOSTICS v_restored_count = ROW_COUNT;
        IF v_restored_count <> array_length(v_original_request_numbers, 1) THEN
            RAISE EXCEPTION '原申请单状态已变化，取消合并已中止';
        END IF;

        -- 步骤2：将运单重新分配回原申请单
        -- 遍历每个原申请单，恢复其运单关联
        FOR v_original_request IN
            SELECT id, request_number
            FROM public.invoice_requests
            WHERE request_number = ANY(v_original_request_numbers)
        LOOP
            -- 更新运单，重新关联回原申请单（原申请单的明细在合并时保留）
            UPDATE public.logistics_records
            SET invoice_request_id = v_original_request.id,
                invoice_status = 'Processing',  -- 恢复为Processing状态
                updated_at = NOW()
            WHERE invoice_request_id = v_merged_request.id
              AND id IN (
                    SELECT logistics_record_id
                    FROM public.invoice_request_details
                    WHERE invoice_request_id = v_original_request.id
              );

            -- 更新合作方成本，重新关联回原申请单（只回退仍指向合并申请单的成本行）
            UPDATE public.logistics_partner_costs
            SET invoice_request_id = v_original_request.id,
                updated_at = NOW()
            WHERE invoice_request_id = v_merged_request.id
              AND logistics_record_id IN (
                    SELECT logistics_record_id
                    FROM public.invoice_request_details
                    WHERE invoice_request_id = v_original_request.id
              );
        END LOOP;

        -- 步骤3：删除合并申请单的明细
        DELETE FROM public.invoice_request_details
        WHERE invoice_request_id = v_merged_request.id;

        -- 步骤4：删除合并申请单（条件删除 + 行数校验）
        DELETE FROM public.invoice_requests
        WHERE id = v_merged_request.id
          AND status = 'Pending';

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        IF v_rows = 0 THEN
            RAISE EXCEPTION '合并申请单状态已变化，取消合并已中止';
        END IF;

        RETURN jsonb_build_object(
            'success', true,
            'message', '取消合并成功',
            'deleted_request_number', p_merged_request_number,
            'restored_count', v_restored_count,
            'restored_requests', v_original_request_numbers
        );

    EXCEPTION WHEN OTHERS THEN
        -- 出错时自动回滚
        RETURN jsonb_build_object(
            'success', false,
            'message', '取消合并失败: ' || SQLERRM
        );
    END;
END;
$function$;

COMMIT;
