-- ============================================================================
-- F9：merge_payment_requests / unmerge_payment_request
-- 现状：两函数都依赖不存在的表 public.payment_request_details；merge 还引用 payment_requests 上不存在的列
--       paying_partner_id / paying_partner_full_name / paying_partner_bank_* / paying_partner_branch_name / total_amount
--       → 线上调用必然失败（merge 返回 success:false "合并失败"，unmerge 同理）。
-- 现按线上真实结构改写：
--   明细表 = payment_items(payment_request_id, logistics_record_id, user_id)，主键 (payment_request_id, logistics_record_id)
--   新合并单写入 logistics_record_ids（列表/审批/付款/取消付款都依赖它）
--   合并后：运单 logistics_records.payment_request_id 与成本行 logistics_partner_costs.payment_request_id 改指向新单
--   权限：finance.create_payment_request（原函数没有权限校验）
--   申请单行 FOR UPDATE；原单置 Merged 时带 AND status='Pending' 并校验 ROW_COUNT
-- unmerge_payment_request 同步改为基于 payment_items（否则改了 merge 之后 unmerge 仍然报错）。签名均不变。
-- ============================================================================
BEGIN;

CREATE OR REPLACE FUNCTION public.merge_payment_requests(p_request_ids text[])
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth'
AS $function$
DECLARE
    v_new_request_id TEXT;
    v_new_request_uuid UUID;
    v_old_request_uuids UUID[];
    v_ids TEXT[];
    v_all_waybill_ids UUID[];
    v_total_amount NUMERIC := 0;
    v_record_count INTEGER;
    v_cnt INTEGER;
    v_rows INTEGER;
    v_current_user_id UUID;
BEGIN
    v_current_user_id := auth.uid();
    IF v_current_user_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'message', '用户未登录');
    END IF;

    IF NOT public.has_function_permission('finance.create_payment_request') THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', '权限不足：您没有合并付款申请单的权限。需要 finance.create_payment_request 权限'
        );
    END IF;

    -- 验证1：至少2个申请单，且不能重复
    IF p_request_ids IS NULL OR array_length(p_request_ids, 1) < 2 THEN
        RETURN jsonb_build_object('success', false, 'message', '至少需要选择2个付款申请单');
    END IF;

    SELECT array_agg(DISTINCT x) INTO v_ids FROM unnest(p_request_ids) AS x;
    IF array_length(v_ids, 1) <> array_length(p_request_ids, 1) THEN
        RETURN jsonb_build_object('success', false, 'message', '申请单号存在重复，请刷新后重试');
    END IF;

    BEGIN
        -- 锁定全部原申请单
        PERFORM 1
        FROM public.payment_requests
        WHERE request_id = ANY(v_ids)
        ORDER BY created_at, id
        FOR UPDATE;

        -- 验证2：所有申请单必须存在
        SELECT COUNT(*) INTO v_cnt FROM public.payment_requests WHERE request_id = ANY(v_ids);
        IF v_cnt <> array_length(v_ids, 1) THEN
            RETURN jsonb_build_object('success', false, 'message', '部分付款申请单不存在，请刷新后重试');
        END IF;

        -- 验证3：所有申请单状态为"待审核"
        IF EXISTS (
            SELECT 1 FROM public.payment_requests
            WHERE request_id = ANY(v_ids)
              AND status <> 'Pending'
        ) THEN
            RETURN jsonb_build_object('success', false, 'message', '只能合并"待审核"状态的申请单');
        END IF;

        SELECT array_agg(id) INTO v_old_request_uuids
        FROM public.payment_requests
        WHERE request_id = ANY(v_ids);

        -- 收集所有运单ID（自动去重）：logistics_record_ids ∪ payment_items
        SELECT array_agg(DISTINCT rid), COUNT(DISTINCT rid)
        INTO v_all_waybill_ids, v_record_count
        FROM (
            SELECT unnest(pr.logistics_record_ids) AS rid
            FROM public.payment_requests pr
            WHERE pr.request_id = ANY(v_ids)
            UNION
            SELECT pi.logistics_record_id AS rid
            FROM public.payment_items pi
            WHERE pi.payment_request_id = ANY(v_old_request_uuids)
        ) s;

        IF v_all_waybill_ids IS NULL OR array_length(v_all_waybill_ids, 1) = 0 THEN
            RETURN jsonb_build_object('success', false, 'message', '所选申请单没有关联的运单，无法合并');
        END IF;

        -- 金额：原申请单占用的合作方成本应付金额合计
        SELECT COALESCE(SUM(lpc.payable_amount), 0) INTO v_total_amount
        FROM public.logistics_partner_costs lpc
        WHERE lpc.payment_request_id = ANY(v_old_request_uuids);

        -- 生成新的合并申请单号
        v_new_request_id := public.generate_merged_payment_request_number();

        -- 创建新的合并付款申请单（必须写 logistics_record_ids）
        INSERT INTO public.payment_requests (
            request_id,
            logistics_record_ids,
            record_count,
            status,
            created_by,
            user_id,
            created_at,
            merged_from_requests,
            is_merged_request,
            merged_count,
            notes
        ) VALUES (
            v_new_request_id,
            v_all_waybill_ids,
            v_record_count,
            'Pending',
            v_current_user_id,
            v_current_user_id,
            NOW(),
            v_ids,
            true,
            array_length(v_ids, 1),
            '由' || array_length(v_ids, 1)::TEXT || '个申请单合并生成：' || array_to_string(v_ids, ', ')
        ) RETURNING id INTO v_new_request_uuid;

        -- 复制所有运单明细到新申请单（去重；原申请单的 payment_items 保留，供取消合并时还原）
        INSERT INTO public.payment_items (
            payment_request_id,
            logistics_record_id,
            user_id
        )
        SELECT
            v_new_request_uuid,
            s.rid,
            v_current_user_id
        FROM (
            SELECT DISTINCT ON (pi.logistics_record_id) pi.logistics_record_id AS rid
            FROM public.payment_items pi
            WHERE pi.payment_request_id = ANY(v_old_request_uuids)
            ORDER BY pi.logistics_record_id
        ) s;

        -- 将原申请单状态改为"已合并"（条件更新 + 行数校验）
        UPDATE public.payment_requests
        SET status = 'Merged',
            updated_at = NOW(),
            notes = COALESCE(notes || ' | ', '') || '已合并到: ' || v_new_request_id
        WHERE request_id = ANY(v_ids)
          AND status = 'Pending';

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        IF v_rows <> array_length(v_ids, 1) THEN
            RAISE EXCEPTION '部分申请单状态已变化，合并已中止';
        END IF;

        -- 更新运单：重新关联到新申请单（付款状态不变，仍为 Processing）
        UPDATE public.logistics_records
        SET payment_request_id = v_new_request_uuid
        WHERE id = ANY(v_all_waybill_ids);

        -- 更新合作方成本：重新关联到新申请单
        UPDATE public.logistics_partner_costs
        SET payment_request_id = v_new_request_uuid
        WHERE payment_request_id = ANY(v_old_request_uuids);

        RETURN jsonb_build_object(
            'success', true,
            'message', '合并成功',
            'new_request_id', v_new_request_id,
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

CREATE OR REPLACE FUNCTION public.unmerge_payment_request(p_merged_request_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth'
AS $function$
DECLARE
    v_merged_request RECORD;
    v_original_request_ids TEXT[];
    v_current_user_id UUID;
    v_restored_count INTEGER := 0;
    v_orig_record_ids UUID[];
    v_rows INTEGER;
    v_original_request RECORD;
BEGIN
    v_current_user_id := auth.uid();
    IF v_current_user_id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'message', '用户未登录');
    END IF;

    IF NOT public.has_function_permission('finance.create_payment_request') THEN
        RETURN jsonb_build_object(
            'success', false,
            'message', '权限不足：您没有取消合并付款申请单的权限。需要 finance.create_payment_request 权限'
        );
    END IF;

    BEGIN
        -- 锁定合并申请单
        SELECT * INTO v_merged_request
        FROM public.payment_requests
        WHERE request_id = p_merged_request_id
          AND is_merged_request = true
        FOR UPDATE;

        IF NOT FOUND THEN
            RETURN jsonb_build_object('success', false, 'message', '申请单不存在或不是合并申请单');
        END IF;

        -- 只能取消Pending状态
        IF v_merged_request.status <> 'Pending' THEN
            RETURN jsonb_build_object('success', false, 'message', '只能取消"待审核"状态的合并申请单');
        END IF;

        v_original_request_ids := v_merged_request.merged_from_requests;

        IF v_original_request_ids IS NULL OR array_length(v_original_request_ids, 1) = 0 THEN
            RETURN jsonb_build_object('success', false, 'message', '该合并申请单缺少原申请单信息，无法取消合并');
        END IF;

        -- 锁定原申请单
        PERFORM 1
        FROM public.payment_requests
        WHERE request_id = ANY(v_original_request_ids)
        ORDER BY created_at, id
        FOR UPDATE;

        -- 恢复原申请单状态（只恢复仍为"已合并"的）
        UPDATE public.payment_requests
        SET status = 'Pending',
            updated_at = NOW(),
            notes = COALESCE(
                regexp_replace(notes, ' \| 已合并到:.*$', ''),
                ''
            ) || ' | 已从' || p_merged_request_id || '取消合并'
        WHERE request_id = ANY(v_original_request_ids)
          AND status = 'Merged';

        GET DIAGNOSTICS v_restored_count = ROW_COUNT;
        IF v_restored_count = 0 THEN
            RETURN jsonb_build_object('success', false, 'message', '原申请单均已不在"已合并"状态，无法取消合并');
        END IF;

        -- 将运单/成本行重新分配回原申请单（依据 payment_items；无明细的旧单回退用 logistics_record_ids）
        FOR v_original_request IN
            SELECT pr.id, pr.request_id, pr.logistics_record_ids
            FROM public.payment_requests pr
            WHERE pr.request_id = ANY(v_original_request_ids)
        LOOP
            SELECT COALESCE(array_agg(DISTINCT pi.logistics_record_id), '{}'::uuid[])
            INTO v_orig_record_ids
            FROM public.payment_items pi
            WHERE pi.payment_request_id = v_original_request.id;

            IF v_orig_record_ids = '{}'::uuid[] THEN
                v_orig_record_ids := COALESCE(v_original_request.logistics_record_ids, '{}'::uuid[]);
            END IF;

            UPDATE public.logistics_records
            SET payment_request_id = v_original_request.id
            WHERE payment_request_id = v_merged_request.id
              AND id = ANY(v_orig_record_ids);

            UPDATE public.logistics_partner_costs
            SET payment_request_id = v_original_request.id
            WHERE payment_request_id = v_merged_request.id
              AND logistics_record_id = ANY(v_orig_record_ids);
        END LOOP;

        -- 删除合并申请单的明细
        DELETE FROM public.payment_items
        WHERE payment_request_id = v_merged_request.id;

        -- 删除合并申请单（条件删除 + 行数校验）
        DELETE FROM public.payment_requests
        WHERE id = v_merged_request.id
          AND status = 'Pending';

        GET DIAGNOSTICS v_rows = ROW_COUNT;
        IF v_rows = 0 THEN
            RAISE EXCEPTION '合并申请单状态已变化，取消合并已中止';
        END IF;

        RETURN jsonb_build_object(
            'success', true,
            'message', '取消合并成功',
            'deleted_request_id', p_merged_request_id,
            'restored_count', v_restored_count,
            'restored_requests', v_original_request_ids
        );

    EXCEPTION WHEN OTHERS THEN
        RETURN jsonb_build_object('success', false, 'message', '取消合并失败: ' || SQLERRM);
    END;
END;
$function$;

COMMIT;
