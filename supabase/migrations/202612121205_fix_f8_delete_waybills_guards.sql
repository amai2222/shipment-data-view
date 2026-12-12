-- ============================================================================
-- F8：按项目删除运单的拦截条件扩大
--   原：只拦截 Pending/Approved 申请单关联的运单（delete_waybills_by_project 甚至完全不拦截）
--   现：拦截"任何未作废（status 非 Rejected/Voided/Merged）申请单关联的运单"，
--       以及 payment_status='Paid' 或 invoice_status='Invoiced' 的运单；被拦截的运单跳过并计数。
-- 签名不变；返回键保持兼容，delete_waybills_by_project 新增 skipped_count。
-- ============================================================================
BEGIN;

CREATE OR REPLACE FUNCTION public.delete_waybills_by_project_and_date(p_project_name text, p_start_date text DEFAULT NULL::text, p_end_date text DEFAULT NULL::text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_project_id UUID;
    v_target_record_ids UUID[];
    v_original_record_ids UUID[];  -- 保存原始的目标运单ID列表
    v_deleted_logistics_count INTEGER := 0;
    v_deleted_costs_count INTEGER := 0;
    v_skipped_count INTEGER := 0;  -- 跳过的运单数量
    v_start_date DATE;
    v_end_date DATE;
    v_message TEXT;  -- 用于构建返回消息
BEGIN
  IF NOT public.has_function_permission('data.delete') THEN
    RAISE EXCEPTION '权限不足：需要 data.delete 权限' USING ERRCODE = '42501';
  END IF;

    -- ========== 第1步：验证项目 ==========
    SELECT id INTO v_project_id
    FROM public.projects
    WHERE name = p_project_name;

    IF v_project_id IS NULL THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', '找不到名为 "' || p_project_name || '" 的项目',
            'deleted_logistics_count', 0,
            'deleted_costs_count', 0
        );
    END IF;

    -- 转换日期参数：将 TEXT 转换为 DATE，空字符串或 NULL 转换为 NULL
    v_start_date :=
        CASE
            WHEN p_start_date IS NULL OR p_start_date = '' THEN NULL
            ELSE p_start_date::DATE
        END;
    v_end_date :=
        CASE
            WHEN p_end_date IS NULL OR p_end_date = '' THEN NULL
            ELSE p_end_date::DATE
        END;

    -- ========== 第2步：查找符合条件的运单ID ==========
    -- ✅ 使用 +08:00 时区转换，确保按中国时区日期进行比较
    SELECT array_agg(id)
    INTO v_target_record_ids
    FROM public.logistics_records
    WHERE project_id = v_project_id
      AND (v_start_date IS NULL OR
           loading_date >= (v_start_date::text || ' 00:00:00+08:00')::timestamptz)
      AND (v_end_date IS NULL OR
           loading_date < ((v_end_date::text || ' 23:59:59+08:00')::timestamptz + INTERVAL '1 second'));

    -- 如果没有找到任何运单记录，返回提示
    IF v_target_record_ids IS NULL OR array_length(v_target_record_ids, 1) = 0 THEN
        RETURN jsonb_build_object(
            'success', true,
            'message', '没有找到符合条件的运单记录，无需删除',
            'deleted_logistics_count', 0,
            'deleted_costs_count', 0,
            'skipped_count', 0
        );
    END IF;

    -- 保存原始的目标运单ID列表（用于计算跳过的数量）
    v_original_record_ids := v_target_record_ids;

    -- ========== 第3步：筛选可删除的运单 ==========
    -- 受保护的运单：关联了任何未作废的付款/开票申请，或已付款/已开票
    WITH protected_record_ids AS (
        -- 关联了未作废付款申请的运单（已合并的原申请单其运单已归属合并单，由合并单保护）
        SELECT DISTINCT unnest(pr.logistics_record_ids) AS record_id
        FROM public.payment_requests pr
        WHERE pr.logistics_record_ids && v_target_record_ids
          AND COALESCE(pr.status, '') NOT IN ('Rejected', 'Voided', 'Merged')

        UNION

        -- 关联了未作废发票申请的运单
        SELECT DISTINCT ird.logistics_record_id AS record_id
        FROM public.invoice_requests ir
        JOIN public.invoice_request_details ird ON ir.id = ird.invoice_request_id
        WHERE ird.logistics_record_id = ANY(v_target_record_ids)
          AND COALESCE(ir.status, '') NOT IN ('Rejected', 'Voided', 'Merged')

        UNION

        -- 已付款或已开票的运单
        SELECT lr.id AS record_id
        FROM public.logistics_records lr
        WHERE lr.id = ANY(v_target_record_ids)
          AND (lr.payment_status = 'Paid' OR lr.invoice_status = 'Invoiced')
    ),
    deletable_record_ids AS (
        -- 从目标运单ID中排除受保护的运单ID
        SELECT id
        FROM unnest(v_target_record_ids) AS id
        WHERE id NOT IN (SELECT record_id FROM protected_record_ids)
    )
    SELECT array_agg(id)
    INTO v_target_record_ids
    FROM deletable_record_ids;

    -- 计算跳过的运单数量
    v_skipped_count := array_length(v_original_record_ids, 1) - COALESCE(array_length(v_target_record_ids, 1), 0);

    -- 如果没有可删除的运单，返回提示
    IF v_target_record_ids IS NULL OR array_length(v_target_record_ids, 1) = 0 THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', format('所有选中的 %s 条运单都关联了未作废的付款申请或发票申请，或已付款/已开票，无法删除。请先作废相关申请。', v_skipped_count),
            'deleted_logistics_count', 0,
            'deleted_costs_count', 0,
            'skipped_count', v_skipped_count
        );
    END IF;

    -- ========== 第4步：删除关联的成本记录 ==========
    WITH deleted_rows AS (
        DELETE FROM public.logistics_partner_costs
        WHERE logistics_record_id = ANY(v_target_record_ids)
        RETURNING 1
    )
    SELECT COUNT(*) INTO v_deleted_costs_count FROM deleted_rows;

    -- ========== 第5步：删除运单记录 ==========
    WITH deleted_rows AS (
        DELETE FROM public.logistics_records
        WHERE id = ANY(v_target_record_ids)
        RETURNING 1
    )
    SELECT COUNT(*) INTO v_deleted_logistics_count FROM deleted_rows;

    -- ========== 第6步：返回结果 ==========
    IF v_skipped_count > 0 THEN
        v_message := format('成功删除 %s 条运单记录和 %s 条成本记录。跳过了 %s 条已付款/已开票或关联了未作废申请的运单。',
                           v_deleted_logistics_count,
                           v_deleted_costs_count,
                           v_skipped_count);
    ELSE
        v_message := format('成功删除 %s 条运单记录和 %s 条成本记录',
                           v_deleted_logistics_count,
                           v_deleted_costs_count);
    END IF;

    RETURN jsonb_build_object(
        'success', true,
        'message', v_message,
        'deleted_logistics_count', v_deleted_logistics_count,
        'deleted_costs_count', v_deleted_costs_count,
        'skipped_count', v_skipped_count,
        'project_name', p_project_name,
        'start_date', p_start_date,
        'end_date', p_end_date
    );

EXCEPTION WHEN SQLSTATE '42501' THEN RAISE; WHEN OTHERS THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', '删除运单时发生错误: ' || SQLERRM,
            'deleted_logistics_count', 0,
            'deleted_costs_count', 0
        );
END;
$function$;

CREATE OR REPLACE FUNCTION public.delete_waybills_by_project(p_project_name text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    -- 用于存储操作过程中的中间数据和计数
    v_project_id UUID;
    v_target_record_ids UUID[];
    v_original_record_ids UUID[];
    v_skipped_count INT := 0;
    v_deleted_logistics_count INT;
    v_deleted_costs_count INT;
BEGIN
  IF NOT public.has_function_permission('data.delete') THEN
    RAISE EXCEPTION '权限不足：需要 data.delete 权限' USING ERRCODE = '42501';
  END IF;

    -- 首先，根据项目名称找到项目ID
    SELECT id INTO v_project_id FROM public.projects WHERE name = p_project_name;

    -- 如果找不到项目ID，则返回错误
    IF v_project_id IS NULL THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', '找不到名为 "' || p_project_name || '" 的项目',
            'deleted_logistics_count', 0,
            'deleted_costs_count', 0
        );
    END IF;

    -- 第1步：找出所有属于该项目的运单记录ID
    SELECT array_agg(id)
    INTO v_original_record_ids
    FROM public.logistics_records
    WHERE project_id = v_project_id;

    -- 如果没有找到任何运单记录，则返回提示
    IF v_original_record_ids IS NULL OR array_length(v_original_record_ids, 1) = 0 THEN
        RETURN jsonb_build_object(
            'success', true,
            'message', '项目 "' || p_project_name || '" 下没有找到任何运单记录，无需删除',
            'deleted_logistics_count', 0,
            'deleted_costs_count', 0,
            'skipped_count', 0
        );
    END IF;

    -- 第2步：排除受保护的运单（关联未作废申请，或已付款/已开票），只删除其余运单
    WITH protected_record_ids AS (
        SELECT DISTINCT unnest(pr.logistics_record_ids) AS record_id
        FROM public.payment_requests pr
        WHERE pr.logistics_record_ids && v_original_record_ids
          AND COALESCE(pr.status, '') NOT IN ('Rejected', 'Voided', 'Merged')

        UNION

        SELECT DISTINCT ird.logistics_record_id AS record_id
        FROM public.invoice_requests ir
        JOIN public.invoice_request_details ird ON ir.id = ird.invoice_request_id
        WHERE ird.logistics_record_id = ANY(v_original_record_ids)
          AND COALESCE(ir.status, '') NOT IN ('Rejected', 'Voided', 'Merged')

        UNION

        SELECT lr.id AS record_id
        FROM public.logistics_records lr
        WHERE lr.id = ANY(v_original_record_ids)
          AND (lr.payment_status = 'Paid' OR lr.invoice_status = 'Invoiced')
    )
    SELECT array_agg(id)
    INTO v_target_record_ids
    FROM unnest(v_original_record_ids) AS id
    WHERE id NOT IN (SELECT record_id FROM protected_record_ids);

    v_skipped_count := array_length(v_original_record_ids, 1) - COALESCE(array_length(v_target_record_ids, 1), 0);

    IF v_target_record_ids IS NULL OR array_length(v_target_record_ids, 1) = 0 THEN
        RETURN jsonb_build_object(
            'success', false,
            'error', format('项目下全部 %s 条运单都已付款/已开票或关联了未作废的付款申请/发票申请，无法删除。请先作废相关申请。', v_skipped_count),
            'deleted_logistics_count', 0,
            'deleted_costs_count', 0,
            'skipped_count', v_skipped_count
        );
    END IF;

    -- 第3步：使用捕获到的ID，删除所有相关的【物流合作方成本】记录
    WITH deleted_rows AS (
        DELETE FROM public.logistics_partner_costs
        WHERE logistics_record_id = ANY(v_target_record_ids)
        RETURNING 1
    )
    SELECT count(*) INTO v_deleted_costs_count FROM deleted_rows;

    -- 第4步：使用相同的ID数组，删除所有【运单记录】本身
    WITH deleted_rows AS (
        DELETE FROM public.logistics_records
        WHERE id = ANY(v_target_record_ids)
        RETURNING 1
    )
    SELECT count(*) INTO v_deleted_logistics_count FROM deleted_rows;

    -- 第5步：返回执行结果
    RETURN jsonb_build_object(
        'success', true,
        'message', CASE
            WHEN v_skipped_count > 0 THEN format('删除操作成功完成，删除 %s 条运单；跳过 %s 条已付款/已开票或关联了未作废申请的运单', v_deleted_logistics_count, v_skipped_count)
            ELSE '删除操作成功完成'
        END,
        'project_name', p_project_name,
        'deleted_logistics_count', v_deleted_logistics_count,
        'deleted_costs_count', v_deleted_costs_count,
        'skipped_count', v_skipped_count
    );

EXCEPTION WHEN SQLSTATE '42501' THEN RAISE; WHEN OTHERS THEN
    -- 如果发生任何错误，返回错误信息
    RETURN jsonb_build_object(
        'success', false,
        'error', '删除操作失败: ' || SQLERRM,
        'deleted_logistics_count', 0,
        'deleted_costs_count', 0
    );
END;
$function$;

COMMIT;
