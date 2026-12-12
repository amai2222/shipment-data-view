-- ============================================================================
-- F7 并发保护 + F11 单号重试（签名均不变）
--  F7 以下函数在读写申请单/运单/成本行之前 SELECT ... FOR UPDATE；
--      状态更新带 AND status = '<期望的原状态>' 并校验 ROW_COUNT，为 0 时按"已被他人处理"计失败：
--      batch_approve_payment_requests_1126 / pay_payment_request_1126 / batch_pay_payment_requests_1126 /
--      approve_payment_request / approve_invoice_request_v2_1126 /
--      rollback_payment_request_approval_1126 / batch_rollback_payment_approval_1126 /
--      save_invoice_request_1126 / process_payment_application_1126
--      （batch_approve_invoice_requests_1126 委托 approve_invoice_request_v2_1126，自带逐单异常隔离，无需改动）
--  F11 process_payment_application_1120 的付款申请单号改为"撞唯一约束则换号重试"。
-- ============================================================================
BEGIN;

-- ---------------------------------------------------------------------------
-- approve_payment_request：Pending -> Approved
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.approve_payment_request(p_request_id text)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth'
AS $function$
DECLARE
  v_request record;
  v_record_ids UUID[];
  v_updated_count INTEGER := 0;
  v_rows INTEGER;
  v_notified_count INTEGER := 0;
BEGIN
  IF NOT public.has_function_permission('finance.approve_payment') THEN
    RAISE EXCEPTION '权限不足：需要 finance.approve_payment 权限' USING ERRCODE = '42501';
  END IF;

  -- 锁定申请单行
  SELECT * INTO v_request
  FROM public.payment_requests
  WHERE request_id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'message', '付款申请单不存在');
  END IF;

  IF v_request.status <> 'Pending' THEN
    RETURN jsonb_build_object('success', false, 'message', format('申请单当前状态为"%s"，不是待审核状态，可能已被他人处理', v_request.status));
  END IF;

  v_record_ids := v_request.logistics_record_ids;

  IF v_record_ids IS NULL OR array_length(v_record_ids, 1) = 0 THEN
    RETURN jsonb_build_object('success', false, 'message', '未找到关联的运单');
  END IF;

  -- 条件更新 + 行数校验
  UPDATE public.payment_requests
  SET status = 'Approved',
      updated_at = NOW()
  WHERE id = v_request.id
    AND status = 'Pending';

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows = 0 THEN
    RETURN jsonb_build_object('success', false, 'message', '申请单已被他人处理，审批未执行');
  END IF;

  UPDATE public.logistics_records
  SET payment_status = 'Approved'
  WHERE id = ANY(v_record_ids)
    AND payment_status = 'Processing';

  GET DIAGNOSTICS v_updated_count = ROW_COUNT;

  v_notified_count := public.notify_drivers_on_payment_approval(p_request_id, v_record_ids);

  RETURN jsonb_build_object(
    'success', true,
    'message', format('已审批通过，更新了%s条运单状态，已通知%s位司机', v_updated_count, v_notified_count),
    'updated_count', v_updated_count,
    'notified_count', v_notified_count
  );
END;
$function$;

-- ---------------------------------------------------------------------------
-- batch_approve_payment_requests_1126：Pending -> Approved
-- ---------------------------------------------------------------------------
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
                notes = COALESCE(notes, '') || ' [批量审批]'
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

-- ---------------------------------------------------------------------------
-- pay_payment_request_1126：Approved -> Paid
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.pay_payment_request_1126(p_request_id text)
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
  IF NOT public.has_function_permission('finance.pay_payment') THEN
    RAISE EXCEPTION '权限不足：您没有完成付款的权限。请联系管理员在权限管理中分配 "finance.pay_payment" 权限。';
  END IF;

  -- 锁定申请单行
  SELECT * INTO v_request
  FROM public.payment_requests
  WHERE request_id = p_request_id
  FOR UPDATE;

  v_record_ids := v_request.logistics_record_ids;

  IF NOT FOUND OR v_request.status <> 'Approved' THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', '申请单未审批或未找到关联运单'
    );
  END IF;

  IF v_record_ids IS NULL OR array_length(v_record_ids, 1) = 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', '申请单未审批或未找到关联运单'
    );
  END IF;

  -- 条件更新 + 行数校验
  UPDATE public.payment_requests
  SET status = 'Paid'
  WHERE id = v_request.id
    AND status = 'Approved';

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows = 0 THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', '申请单已被他人处理，付款未执行'
    );
  END IF;

  UPDATE public.logistics_records
  SET
    payment_status = 'Paid',
    payment_completed_at = NOW()
  WHERE id = ANY(v_record_ids)
    AND payment_status = 'Approved';

  GET DIAGNOSTICS v_updated_count = ROW_COUNT;

  UPDATE public.logistics_partner_costs
  SET
    payment_status = 'Paid',
    payment_completed_at = NOW()
  WHERE logistics_record_id = ANY(v_record_ids)
    AND payment_status = 'Processing';

  RETURN jsonb_build_object(
    'success', true,
    'message', format('付款完成，%s条运单状态已更新为"已支付"', v_updated_count),
    'updated_count', v_updated_count
  );
END;
$function$;

-- ---------------------------------------------------------------------------
-- batch_pay_payment_requests_1126：逐单隔离，失败的计入 failed_count
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.batch_pay_payment_requests_1126(p_request_ids text[])
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_total_updated INTEGER := 0;
  v_failed_count INTEGER := 0;
  v_failed_requests TEXT[] := '{}';
  v_request_id TEXT;
  v_result JSONB;
BEGIN
  IF NOT public.has_function_permission('finance.pay_payment') THEN
    RAISE EXCEPTION '权限不足：您没有完成付款的权限。请联系管理员在权限管理中分配 "finance.pay_payment" 权限。';
  END IF;

  FOREACH v_request_id IN ARRAY p_request_ids
  LOOP
    BEGIN
      -- pay_payment_request_1126 内部已加行锁 + 条件更新 + 行数校验
      v_result := public.pay_payment_request_1126(v_request_id);
      IF (v_result->>'success')::BOOLEAN THEN
        v_total_updated := v_total_updated + 1;
      ELSE
        v_failed_count := v_failed_count + 1;
        v_failed_requests := array_append(v_failed_requests, v_request_id);
      END IF;
    EXCEPTION WHEN OTHERS THEN
      v_failed_count := v_failed_count + 1;
      v_failed_requests := array_append(v_failed_requests, v_request_id);
      RAISE WARNING '付款申请单 % 失败: %', v_request_id, SQLERRM;
    END;
  END LOOP;

  RETURN jsonb_build_object(
    'success', true,
    'message', format('已完成%s个付款申请的付款，失败%s个（状态不符或已被他人处理）', v_total_updated, v_failed_count),
    'paid_count', v_total_updated,
    'failed_count', v_failed_count,
    'failed_requests', v_failed_requests
  );
END;
$function$;

-- ---------------------------------------------------------------------------
-- approve_invoice_request_v2_1126：Pending -> Approved
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.approve_invoice_request_v2_1126(p_request_number text)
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
    IF NOT public.has_function_permission('finance.approve_invoice') THEN
        RAISE EXCEPTION '权限不足：您没有审批开票申请的权限。请联系管理员在权限管理中分配 "finance.approve_invoice" 权限。';
    END IF;

    -- 锁定申请单行
    SELECT * INTO v_request
    FROM public.invoice_requests
    WHERE request_number = p_request_number
    FOR UPDATE;

    IF NOT FOUND THEN
        RAISE EXCEPTION '开票申请不存在: %', p_request_number;
    END IF;

    IF v_request.status <> 'Pending' THEN
        RAISE EXCEPTION '只能审批待审核状态的申请，当前状态: %（可能已被他人处理）', v_request.status;
    END IF;

    SELECT ARRAY_AGG(DISTINCT logistics_record_id)
    INTO v_record_ids
    FROM public.invoice_request_details
    WHERE invoice_request_id = v_request.id;

    -- 1. 更新申请单状态（条件更新 + 行数校验）
    UPDATE public.invoice_requests
    SET
        status = 'Approved',
        approved_by = auth.uid(),
        approved_at = NOW(),
        updated_at = NOW()
    WHERE id = v_request.id
      AND status = 'Pending';

    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows = 0 THEN
        RAISE EXCEPTION '开票申请 % 已被他人处理，审批未执行', p_request_number;
    END IF;

    -- 2. 更新运单开票状态：Processing -> Approved
    IF v_record_ids IS NOT NULL AND array_length(v_record_ids, 1) > 0 THEN
        UPDATE public.logistics_records
        SET invoice_status = 'Approved'
        WHERE id = ANY(v_record_ids)
          AND invoice_status = 'Processing';

        GET DIAGNOSTICS v_updated_count = ROW_COUNT;
    END IF;

    -- 3. 更新合作方成本开票状态
    UPDATE public.logistics_partner_costs
    SET invoice_status = 'Approved'
    WHERE invoice_request_id = v_request.id
      AND invoice_status = 'Processing';

    RETURN jsonb_build_object(
        'success', true,
        'message', format('开票申请已审批通过，%s条运单状态已更新为"开票审核通过"', v_updated_count),
        'request_number', p_request_number,
        'updated_count', v_updated_count
    );
END;
$function$;

-- ---------------------------------------------------------------------------
-- rollback_payment_request_approval_1126：Approved -> Pending
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.rollback_payment_request_approval_1126(p_request_id text)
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
  IF NOT public.has_function_permission('finance.rollback_payment_approval') THEN
    RAISE EXCEPTION '权限不足：您没有回滚付款审批的权限。请联系管理员在权限管理中分配 "finance.rollback_payment_approval" 权限。';
  END IF;

  -- 锁定申请单行
  SELECT * INTO v_request
  FROM public.payment_requests
  WHERE request_id = p_request_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RETURN jsonb_build_object('success', false, 'message', '付款申请单不存在');
  END IF;

  IF v_request.status <> 'Approved' THEN
    RETURN jsonb_build_object(
      'success', false,
      'message', format('只有"已审批待支付"状态的申请单才能取消审批，当前状态: %s（可能已被他人处理）', v_request.status)
    );
  END IF;

  v_record_ids := v_request.logistics_record_ids;

  -- 条件更新 + 行数校验
  UPDATE public.payment_requests
  SET status = 'Pending',
      updated_at = NOW()
  WHERE id = v_request.id
    AND status = 'Approved';

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows = 0 THEN
    RETURN jsonb_build_object('success', false, 'message', '申请单已被他人处理，取消审批未执行');
  END IF;

  UPDATE public.logistics_records
  SET payment_status = 'Processing'
  WHERE id = ANY(v_record_ids)
    AND payment_status = 'Approved';

  GET DIAGNOSTICS v_updated_count = ROW_COUNT;

  RETURN jsonb_build_object(
    'success', true,
    'message', format('取消审批成功，%s条运单状态已回退到"已申请支付"', v_updated_count),
    'updated_count', v_updated_count
  );
END;
$function$;

-- ---------------------------------------------------------------------------
-- batch_rollback_payment_approval_1126：逐单隔离
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.batch_rollback_payment_approval_1126(p_request_ids text[])
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_total_updated INTEGER := 0;
  v_total_skipped INTEGER := 0;
  v_skipped_requests TEXT[] := '{}';
  v_request_id TEXT;
  v_result JSONB;
BEGIN
  IF NOT public.has_function_permission('finance.rollback_payment_approval') THEN
    RAISE EXCEPTION '权限不足：您没有批量回滚付款审批的权限。请联系管理员在权限管理中分配 "finance.rollback_payment_approval" 权限。';
  END IF;

  FOREACH v_request_id IN ARRAY p_request_ids
  LOOP
    BEGIN
      -- rollback_payment_request_approval_1126 内部已加行锁 + 条件更新 + 行数校验
      v_result := public.rollback_payment_request_approval_1126(v_request_id);
      IF (v_result->>'success')::BOOLEAN THEN
        v_total_updated := v_total_updated + 1;
      ELSE
        v_total_skipped := v_total_skipped + 1;
        v_skipped_requests := array_append(v_skipped_requests, v_request_id);
      END IF;
    EXCEPTION WHEN OTHERS THEN
      v_total_skipped := v_total_skipped + 1;
      v_skipped_requests := array_append(v_skipped_requests, v_request_id);
      RAISE WARNING '取消审批失败 %: %', v_request_id, SQLERRM;
    END;
  END LOOP;

  RETURN jsonb_build_object(
    'success', true,
    'message', format('已取消%s个审批，跳过%s个', v_total_updated, v_total_skipped),
    'rollback_count', v_total_updated,
    'skipped_count', v_total_skipped,
    'skipped_requests', v_skipped_requests
  );
END;
$function$;

-- ---------------------------------------------------------------------------
-- save_invoice_request_1126：先锁合作方成本行，再做状态校验；占用成本行时条件更新 + 行数校验
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.save_invoice_request_1126(p_invoice_data jsonb)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_sheets jsonb;
    v_all_partner_cost_ids uuid[];
    v_sheet jsonb;
    v_request_id uuid;
    v_request_number text;
    v_partner_cost_id uuid;
    result_json jsonb;
    created_requests jsonb[] := '{}';
    v_partner_costs jsonb;
    v_partner_cost jsonb;
    v_remarks text;
    v_rows INTEGER;
BEGIN
    BEGIN
        IF p_invoice_data IS NULL
           OR jsonb_typeof(p_invoice_data->'sheets') <> 'array'
           OR jsonb_typeof(p_invoice_data->'all_partner_cost_ids') <> 'array' THEN
            RAISE EXCEPTION '开票申请数据格式不正确';
        END IF;

        -- 提取数据
        v_sheets := p_invoice_data->'sheets';
        v_all_partner_cost_ids := ARRAY(SELECT jsonb_array_elements_text(p_invoice_data->'all_partner_cost_ids'))::uuid[];

        IF v_all_partner_cost_ids IS NULL OR array_length(v_all_partner_cost_ids, 1) = 0
           OR jsonb_array_length(v_sheets) = 0 THEN
            RAISE EXCEPTION '未选择需要开票的运单';
        END IF;

        IF NOT public.has_function_permission('finance.generate_invoice') THEN
            RAISE EXCEPTION '权限不足：您没有创建开票申请的权限。请联系管理员在权限管理中分配 "finance.generate_invoice" 权限。';
        END IF;

        -- 先锁定全部合作方成本行（固定顺序，避免互相死锁），再校验状态
        PERFORM 1
        FROM public.logistics_partner_costs
        WHERE id = ANY(v_all_partner_cost_ids)
        ORDER BY id
        FOR UPDATE;

        IF (SELECT COUNT(*) FROM public.logistics_partner_costs WHERE id = ANY(v_all_partner_cost_ids))
           <> (SELECT COUNT(DISTINCT x) FROM unnest(v_all_partner_cost_ids) x) THEN
            RAISE EXCEPTION '部分合作方成本记录不存在，请刷新后重试';
        END IF;

        -- 验证所有合作方成本记录都是未开票状态
        IF EXISTS (
            SELECT 1 FROM public.logistics_partner_costs
            WHERE id = ANY(v_all_partner_cost_ids)
              AND invoice_status IS DISTINCT FROM 'Uninvoiced'
        ) THEN
            RAISE EXCEPTION '部分合作方成本记录已经申请过开票或已完成开票';
        END IF;

        -- 为每个合作方创建开票申请
        FOR i IN 0..jsonb_array_length(v_sheets)-1 LOOP
            v_sheet := v_sheets->i;

            v_request_number := public.generate_invoice_request_number();

            v_remarks := format('%s申请开票共%s条运单金额¥%s',
                v_sheet->>'invoicing_partner_full_name',
                v_sheet->>'record_count',
                ROUND((v_sheet->>'total_invoiceable')::decimal, 2)
            );

            INSERT INTO invoice_requests (
                request_number,
                invoicing_partner_id,
                partner_id,
                partner_name,
                partner_full_name,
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
                created_by,
                remarks
            ) VALUES (
                v_request_number,
                (v_sheet->>'invoicing_partner_id')::uuid,
                (v_sheet->>'invoicing_partner_id')::uuid,
                v_sheet->>'invoicing_partner_full_name',
                v_sheet->>'invoicing_partner_full_name',
                v_sheet->>'invoicing_partner_full_name',
                v_sheet->>'invoicing_partner_tax_number',
                v_sheet->>'invoicing_partner_company_address',
                v_sheet->>'invoicing_partner_bank_name',
                v_sheet->>'invoicing_partner_bank_account',
                v_sheet->>'invoicing_partner_tax_number',
                v_sheet->>'invoicing_partner_company_address',
                v_sheet->>'invoicing_partner_bank_name',
                v_sheet->>'invoicing_partner_bank_account',
                (v_sheet->>'total_invoiceable')::decimal,
                (v_sheet->>'record_count')::integer,
                auth.uid(),
                v_remarks
            ) RETURNING id INTO v_request_id;

            v_partner_costs := v_sheet->'partner_costs';

            FOR j IN 0..jsonb_array_length(v_partner_costs)-1 LOOP
                v_partner_cost := v_partner_costs->j;
                v_partner_cost_id := (v_partner_cost->>'id')::uuid;

                IF NOT (v_partner_cost_id = ANY(v_all_partner_cost_ids)) THEN
                    RAISE EXCEPTION '合作方成本记录 % 不在本次开票范围内', v_partner_cost_id;
                END IF;

                INSERT INTO invoice_request_details (
                    invoice_request_id,
                    logistics_record_id,
                    amount
                ) VALUES (
                    v_request_id,
                    (v_partner_cost->>'logistics_record_id')::uuid,
                    (v_partner_cost->>'payable_amount')::decimal
                );

                -- 占用成本行：条件更新 + 行数校验（被别的申请单占用即失败）
                UPDATE public.logistics_partner_costs
                SET
                    invoice_status = 'Processing',
                    invoice_request_id = v_request_id,
                    invoice_applied_at = NOW()
                WHERE id = v_partner_cost_id
                  AND invoice_status = 'Uninvoiced';

                GET DIAGNOSTICS v_rows = ROW_COUNT;
                IF v_rows = 0 THEN
                    RAISE EXCEPTION '合作方成本记录 % 已被其他开票申请占用，请刷新后重试', v_partner_cost_id;
                END IF;

                UPDATE public.logistics_records
                SET
                    invoice_status = 'Processing',
                    invoice_request_id = v_request_id,
                    invoice_applied_at = NOW()
                WHERE id = (v_partner_cost->>'logistics_record_id')::uuid;
            END LOOP;

            created_requests := created_requests || jsonb_build_object(
                'request_id', v_request_id,
                'request_number', v_request_number,
                'partner_name', v_sheet->>'invoicing_partner_full_name',
                'total_amount', (v_sheet->>'total_invoiceable')::decimal,
                'record_count', (v_sheet->>'record_count')::integer,
                'remarks', v_remarks
            );
        END LOOP;

        result_json := jsonb_build_object(
            'success', true,
            'message', '开票申请创建成功',
            'created_requests', created_requests,
            'total_requests', jsonb_array_length(to_jsonb(created_requests)),
            'total_partner_costs', array_length(v_all_partner_cost_ids, 1)
        );

        RETURN result_json;

    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION '创建开票申请失败: %', SQLERRM;
    END;
END;
$function$;

-- ---------------------------------------------------------------------------
-- process_payment_application_1126：先锁运单行；只对仍为 Unpaid 的运单建单；单号撞唯一约束则重试
-- ---------------------------------------------------------------------------
CREATE OR REPLACE FUNCTION public.process_payment_application_1126(p_record_ids uuid[])
RETURNS json
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'auth'
AS $function$
DECLARE
    v_request_id UUID;
    v_request_number TEXT;
    v_candidate TEXT;
    v_attempt INTEGER;
    v_eligible_ids UUID[];
    v_skipped_count INTEGER := 0;
    v_record_count INTEGER;
    v_updated_partner_costs INTEGER := 0;
    v_updated_records INTEGER := 0;
    v_rec_id UUID;
    v_rec_max_level INTEGER;
    v_temp_count INTEGER;
    v_expected_count INTEGER;
    v_notes_parts TEXT[] := '{}';
    v_partner_info RECORD;
BEGIN
    IF NOT public.has_function_permission('finance.create_payment_request') THEN
        RAISE EXCEPTION '权限不足：您没有创建付款申请的权限。请联系管理员在权限管理中分配 "finance.create_payment_request" 权限。';
    END IF;

    IF p_record_ids IS NULL OR array_length(p_record_ids, 1) = 0 THEN
        RETURN json_build_object(
            'success', false,
            'message', '未选择需要申请付款的运单'
        );
    END IF;

    BEGIN
        -- 先锁定全部运单行（固定顺序，避免互相死锁）
        PERFORM 1
        FROM public.logistics_records
        WHERE id = ANY(p_record_ids)
        ORDER BY id
        FOR UPDATE;

        -- 锁定后重新筛选：只处理仍为 Unpaid 的运单（其它已属于别的申请单或已支付）
        SELECT array_agg(id ORDER BY id) INTO v_eligible_ids
        FROM public.logistics_records
        WHERE id = ANY(p_record_ids)
          AND payment_status = 'Unpaid';

        IF (SELECT COUNT(*) FROM public.logistics_records WHERE id = ANY(p_record_ids))
           <> (SELECT COUNT(DISTINCT x) FROM unnest(p_record_ids) x) THEN
            RAISE EXCEPTION '部分运单不存在，请刷新后重试';
        END IF;

        IF v_eligible_ids IS NULL OR array_length(v_eligible_ids, 1) = 0 THEN
            RETURN json_build_object(
                'success', false,
                'message', '所选运单均已申请付款或已支付，不能重复申请'
            );
        END IF;

        v_skipped_count := (SELECT COUNT(DISTINCT x) FROM unnest(p_record_ids) x) - array_length(v_eligible_ids, 1);
        v_record_count := array_length(v_eligible_ids, 1);

        -- 生成备注：收集所有需要付款的供应商信息
        FOR v_partner_info IN
            WITH record_max_levels AS (
                SELECT
                    logistics_record_id,
                    MAX(level) as max_level,
                    COUNT(*) as cost_count
                FROM public.logistics_partner_costs
                WHERE logistics_record_id = ANY(v_eligible_ids)
                GROUP BY logistics_record_id
            ),
            record_payment_status AS (
                SELECT id, payment_status
                FROM public.logistics_records
                WHERE id = ANY(v_eligible_ids)
            )
            SELECT
                p.name,
                p.full_name,
                COUNT(DISTINCT lpc.logistics_record_id) as record_count,
                SUM(lpc.payable_amount) as total_amount
            FROM public.logistics_partner_costs lpc
            INNER JOIN record_max_levels rml ON lpc.logistics_record_id = rml.logistics_record_id
            INNER JOIN record_payment_status rps ON lpc.logistics_record_id = rps.id
            INNER JOIN public.partners p ON lpc.partner_id = p.id
            WHERE lpc.logistics_record_id = ANY(v_eligible_ids)
              AND rps.payment_status = 'Unpaid'
              AND (
                  rml.cost_count = 1
                  OR
                  lpc.level < rml.max_level
              )
              AND lpc.payment_status = 'Unpaid'
            GROUP BY p.id, p.name, p.full_name
            ORDER BY total_amount DESC
        LOOP
            v_notes_parts := array_append(
                v_notes_parts,
                format('%s申请付款共%s条运单金额¥%s',
                    COALESCE(v_partner_info.full_name, v_partner_info.name),
                    v_partner_info.record_count,
                    ROUND(v_partner_info.total_amount, 2)
                )
            );
        END LOOP;

        IF array_length(v_notes_parts, 1) IS NULL THEN
            RETURN json_build_object(
                'success', false,
                'message', '按规则排除最高级合作方后，没有需要申请付款的运单'
            );
        END IF;

        -- 创建1个付款申请单；单号撞唯一约束（payment_requests.request_id）时换号重试
        v_request_number := NULL;
        FOR v_attempt IN 1..20 LOOP
            v_candidate := 'FKD' || to_char(NOW(), 'YYYYMMDD') || '-' ||
                           LPAD(FLOOR(RANDOM() * 10000)::TEXT, 4, '0');
            BEGIN
                INSERT INTO public.payment_requests (
                    request_id,
                    logistics_record_ids,
                    record_count,
                    status,
                    notes,
                    created_by,
                    user_id,
                    created_at
                ) VALUES (
                    v_candidate,
                    v_eligible_ids,
                    v_record_count,
                    'Pending',
                    array_to_string(v_notes_parts, '，'),
                    auth.uid(),
                    auth.uid(),
                    NOW()
                ) RETURNING id, request_id INTO v_request_id, v_request_number;

                EXIT;
            EXCEPTION WHEN unique_violation THEN
                -- 单号已被占用，换号重试
                NULL;
            END;
        END LOOP;

        IF v_request_number IS NULL THEN
            RAISE EXCEPTION '生成付款申请单编号失败（重试20次仍冲突），请重新提交';
        END IF;

        -- 创建付款申请明细（关联所有运单）
        INSERT INTO public.payment_items (
            payment_request_id,
            logistics_record_id,
            user_id
        )
        SELECT v_request_id, u.rec_id, auth.uid()
        FROM unnest(v_eligible_ids) AS u(rec_id);

        -- 更新合作方成本状态（只更新低层级的，不更新最高级）
        FOR v_rec_id IN SELECT unnest(v_eligible_ids)
        LOOP
            <<inner_block>>
            DECLARE
                v_cost_count INTEGER;
            BEGIN
                SELECT COUNT(*), MAX(level)
                INTO v_cost_count, v_rec_max_level
                FROM public.logistics_partner_costs
                WHERE logistics_record_id = v_rec_id;

                -- 本次应被占用的成本行数
                SELECT COUNT(*) INTO v_expected_count
                FROM public.logistics_partner_costs
                WHERE logistics_record_id = v_rec_id
                  AND payment_status = 'Unpaid'
                  AND (v_cost_count = 1 OR level < v_rec_max_level);

                IF v_expected_count = 0 THEN
                    EXIT inner_block;
                END IF;

                IF v_cost_count = 1 THEN
                    UPDATE public.logistics_partner_costs
                    SET
                        payment_status = 'Processing',
                        payment_request_id = v_request_id,
                        payment_applied_at = NOW()
                    WHERE logistics_record_id = v_rec_id
                      AND payment_status = 'Unpaid';
                ELSE
                    UPDATE public.logistics_partner_costs
                    SET
                        payment_status = 'Processing',
                        payment_request_id = v_request_id,
                        payment_applied_at = NOW()
                    WHERE logistics_record_id = v_rec_id
                      AND level < v_rec_max_level
                      AND payment_status = 'Unpaid';
                END IF;

                GET DIAGNOSTICS v_temp_count = ROW_COUNT;
                IF v_temp_count <> v_expected_count THEN
                    RAISE EXCEPTION '运单 % 的合作方成本状态已变化，申请未创建，请刷新后重试', v_rec_id;
                END IF;

                v_updated_partner_costs := v_updated_partner_costs + v_temp_count;
            END inner_block;
        END LOOP;

        -- 更新运单状态为Processing（条件更新 + 行数校验）
        UPDATE public.logistics_records
        SET payment_status = 'Processing'
        WHERE id = ANY(v_eligible_ids)
          AND payment_status = 'Unpaid';

        GET DIAGNOSTICS v_updated_records = ROW_COUNT;
        IF v_updated_records <> v_record_count THEN
            RAISE EXCEPTION '部分运单的付款状态已变化，申请未创建，请刷新后重试';
        END IF;

        RETURN json_build_object(
            'success', true,
            'message', format('成功创建1个付款申请单，包含%s条运单%s',
                v_record_count,
                CASE WHEN v_skipped_count > 0 THEN format('，跳过%s条已申请付款或已支付的运单', v_skipped_count) ELSE '' END),
            'request_id', v_request_id,
            'request_number', v_request_number,
            'record_count', v_record_count,
            'skipped_count', v_skipped_count,
            'updated_partner_costs', v_updated_partner_costs,
            'updated_records', v_updated_records
        );

    EXCEPTION WHEN OTHERS THEN
        RAISE EXCEPTION '创建付款申请失败: %', SQLERRM;
    END;
END;
$function$;

COMMIT;
