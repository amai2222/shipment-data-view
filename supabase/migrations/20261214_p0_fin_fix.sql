-- =============================================================================
-- 20261214_p0_fin_fix.sql — P0 资金错误修复（幂等，可重复执行）
-- 目标库: zkzylogistics (PostgreSQL 16 / Supabase)
-- 原则: 不改任何历史 migration；全部使用 CREATE OR REPLACE FUNCTION 覆盖。
--
-- 【P0-FIN-1】利润法乘错变量（x 装货重量 -> x 有效数量）
--   原: v_payable_amount := v_base_amount + (COALESCE(pp.profit_rate,0) * v_loading_weight);
--       ELSE v_payable_amount := v_base_amount + COALESCE(pp.profit_rate,0);
--   新: v_payable_amount := v_base_amount + (COALESCE(pp.profit_rate,0) * v_effective_quantity);
--       ELSE v_payable_amount := v_base_amount;   -- 无有效数量不加价
--   影响: 计车链路(base=1000, profit_rate=50, 30t, 有效数量=1) 2500 -> 1050
--   函数: auto_recalc_on_payable_cost_change(_1120), recalculate_costs_for_chain(_safe/_safe_1120),
--         batch_recalculate_partner_costs(_1120), modify_logistics_record_chain_with_recalc(_1126)
--   页面: 运单新增/编辑、链路修改、合作方配置变更、财务对账批量重算
--
-- 【P0-FIN-3】重算把手工改价行删除重插（is_manually_modified 被翻成 false）
--   原: DELETE FROM logistics_partner_costs WHERE logistics_record_id = v_record_id;
--   新: ... AND COALESCE(is_manually_modified, false) = false;  且已存在 manual 行则 CONTINUE
--   影响: LogisticsRecordModifyActions.tsx 手工改价后，再编辑运单金额被静默覆盖
--   注: 生产表无 cost_source 字段，手工标记实为 is_manually_modified
--
-- 【P0-FIN-2】开票申请总额直接采用前端 total_invoiceable
--   原: (v_sheet->>'total_invoiceable')::decimal 直接写 invoice_requests.total_amount
--   新: 按明细 logistics_partner_costs.payable_amount 求和得 v_server_total，
--       与前端值偏差 > 0.01 时 RAISE WARNING，并一律以后端重算值入库
--   影响: InvoiceRequest.tsx:1207 -> save_invoice_request_1126(jsonb)
--
-- 回滚: 本文件仅覆盖函数体。回滚方式二选一
--   1) 用上线前 pg_get_functiondef 备份的同名函数重新 CREATE OR REPLACE；
--   2) 若尚未提交事务，直接 ROLLBACK。
-- =============================================================================

CREATE OR REPLACE FUNCTION public.auto_recalc_on_payable_cost_change()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
DECLARE
    v_manually_modified_costs JSONB;
    v_project_partners RECORD;
    v_base_amount NUMERIC;
    v_payable_amount NUMERIC;
    v_loading_weight NUMERIC;
    v_effective_quantity NUMERIC; -- P0-FIN-1 修复：利润法按有效数量计价
    v_manual_value NUMERIC;
    v_protected_count INTEGER := 0;
    v_recalc_count INTEGER := 0;
BEGIN
    -- 只在 payable_cost 改变时触发
    IF OLD.payable_cost IS NOT DISTINCT FROM NEW.payable_cost THEN
        RETURN NEW;  -- 司机应收没变，不处理
    END IF;
    
    -- 跳过已付款、已开票或已收款的运单
    IF NEW.payment_status != 'Unpaid' 
       OR (NEW.invoice_status IS NOT NULL AND NEW.invoice_status != 'Uninvoiced')
       OR (NEW.receipt_status IS NOT NULL AND NEW.receipt_status = 'Received') THEN
        RAISE NOTICE '⚠️  运单已付款、已开票或已收款，跳过自动重算';
        RETURN NEW;
    END IF;
    
    RAISE NOTICE '📌 司机应收改变：¥% → ¥%，触发自动重算', OLD.payable_cost, NEW.payable_cost;
    
    -- ✅ 步骤1：保存所有手工修改的记录
    SELECT json_agg(
        json_build_object(
            'partner_id', partner_id,
            'level', level,
            'payable_amount', payable_amount
        )
    )
    INTO v_manually_modified_costs
    FROM logistics_partner_costs
    WHERE logistics_record_id = NEW.id
    AND is_manually_modified = true;
    
    IF v_manually_modified_costs IS NOT NULL THEN
        RAISE NOTICE '✅ 保护手工修改：% 个记录', jsonb_array_length(v_manually_modified_costs);
    END IF;
    
    -- ✅ 步骤2：只删除is_manually_modified=false的记录
    DELETE FROM logistics_partner_costs
    WHERE logistics_record_id = NEW.id
    AND COALESCE(is_manually_modified, false) = false;
    
    -- ✅ 步骤3：重新计算（每个level都独立从payable_cost计算）
    v_base_amount := NEW.payable_cost;  -- 所有level都从这个基础计算
    v_loading_weight := NEW.loading_weight;
    -- P0-FIN-1 修复：有效数量取运单字段，缺失/为0时按计费模式重算
    v_effective_quantity := COALESCE(NULLIF(NEW.effective_quantity, 0),
        public.get_effective_quantity_for_record_1120(
            NEW.loading_weight, NEW.unloading_weight, NEW.project_id, NEW.chain_id));
    
    FOR v_project_partners IN
        SELECT 
            partner_id,
            level,
            tax_rate,
            calculation_method,
            profit_rate
        FROM project_partners
        WHERE project_id = NEW.project_id
        AND chain_id = NEW.chain_id
        ORDER BY level ASC
    LOOP
        -- 检查该合作方是否被手工修改过（已保留，跳过不插入）
        IF v_manually_modified_costs IS NOT NULL THEN
            IF EXISTS (
                SELECT 1
                FROM jsonb_array_elements(v_manually_modified_costs) AS elem
                WHERE (elem->>'partner_id')::UUID = v_project_partners.partner_id
                AND (elem->>'level')::INTEGER = v_project_partners.level
            ) THEN
                v_protected_count := v_protected_count + 1;
                RAISE NOTICE '⏭️  保护手工修改：level=%, 跳过重算', v_project_partners.level;
                CONTINUE;
            END IF;
        END IF;
        
        -- ✅ 每个level都从payable_cost（司机应收）开始计算
        v_base_amount := NEW.payable_cost;
        
        -- 按规则计算应付金额
        IF v_project_partners.calculation_method = 'profit' THEN
            -- P0-FIN-1 修复：利润 = 基础金额 + 利润率 × 有效数量（原为 × 装货重量）
            IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 THEN
                v_payable_amount := v_base_amount + (COALESCE(v_project_partners.profit_rate, 0) * v_effective_quantity);
            ELSE
                -- 有效数量缺失时不加价（原为 + 利润率）
                v_payable_amount := v_base_amount;
            END IF;
        ELSE
            IF v_project_partners.tax_rate IS NOT NULL AND v_project_partners.tax_rate != 1 THEN
                v_payable_amount := v_base_amount / (1 - v_project_partners.tax_rate);
            ELSE
                v_payable_amount := v_base_amount;
            END IF;
        END IF;
        
        v_payable_amount := ROUND(v_payable_amount, 2);
        
        -- 插入新计算的记录
        INSERT INTO logistics_partner_costs (
            logistics_record_id,
            partner_id,
            level,
            base_amount,
            payable_amount,
            tax_rate,
            is_manually_modified
        ) VALUES (
            NEW.id,
            v_project_partners.partner_id,
            v_project_partners.level,
            v_base_amount,  -- 都是payable_cost
            v_payable_amount,
            v_project_partners.tax_rate,
            false
        );
        
        v_recalc_count := v_recalc_count + 1;
    END LOOP;
    
    RAISE NOTICE '✅ 自动重算完成：保护%个手工值，重算%个合作方', v_protected_count, v_recalc_count;
    
    RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.auto_recalc_on_payable_cost_change_1120()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
DECLARE
    v_manually_modified_costs JSONB;
    v_protected_count INTEGER := 0;
    v_recalc_count INTEGER := 0;
    v_base_amount NUMERIC;
    v_payable_amount NUMERIC;
    v_loading_weight NUMERIC;
    v_unloading_weight NUMERIC;
    v_effective_quantity NUMERIC;  -- 新增：有效数量
    v_project_partners RECORD;
BEGIN
    -- 只在 payable_cost 改变时触发
    IF OLD.payable_cost IS NOT DISTINCT FROM NEW.payable_cost THEN
        RETURN NEW;  -- 司机应收没变，不处理
    END IF;
    
    -- ✅ 保护逻辑：只对【未付款 且 未开票 且 未收款】的运单重算
    -- 如果不满足条件（已付款 OR 已开票 OR 已收款），跳过重算
    IF NEW.payment_status != 'Unpaid' 
       OR (NEW.invoice_status IS NOT NULL AND NEW.invoice_status != 'Uninvoiced')
       OR (NEW.receipt_status IS NOT NULL AND NEW.receipt_status = 'Received') THEN
        RAISE NOTICE '⚠️  运单状态不满足重算条件（必须：未付款 且 未开票 且 未收款），跳过自动重算';
        RETURN NEW;
    END IF;
    
    -- 通过上述检查，说明运单状态为：未付款 AND 未开票 AND 未收款 → 允许重算
    
    RAISE NOTICE '📌 司机应收改变：¥% → ¥%，触发自动重算', OLD.payable_cost, NEW.payable_cost;
    
    -- ✅ 步骤1：保存所有手工修改的记录
    SELECT json_agg(
        json_build_object(
            'partner_id', partner_id,
            'level', level,
            'payable_amount', payable_amount
        )
    )
    INTO v_manually_modified_costs
    FROM logistics_partner_costs
    WHERE logistics_record_id = NEW.id
    AND is_manually_modified = true;
    
    IF v_manually_modified_costs IS NOT NULL THEN
        RAISE NOTICE '✅ 保护手工修改：% 个记录', jsonb_array_length(v_manually_modified_costs);
    END IF;
    
    -- ✅ 步骤2：只删除is_manually_modified=false的记录
    DELETE FROM logistics_partner_costs
    WHERE logistics_record_id = NEW.id
    AND COALESCE(is_manually_modified, false) = false;
    
    -- ✅ 步骤3：获取运单基础信息
    v_base_amount := NEW.payable_cost;
    v_loading_weight := NEW.loading_weight;
    v_unloading_weight := NEW.unloading_weight;
    v_effective_quantity := NEW.effective_quantity;
    
    -- 如果有效数量为空，重新计算
    IF v_effective_quantity IS NULL OR v_effective_quantity = 0 THEN
        v_effective_quantity := public.get_effective_quantity_for_record_1120(
            v_loading_weight,
            v_unloading_weight,
            NEW.project_id,
            NEW.chain_id
        );
    END IF;
    
    -- ✅ 步骤4：重新计算所有合作方成本（每个level独立从payable_cost计算）
    FOR v_project_partners IN
        SELECT 
            partner_id,
            level,
            tax_rate,
            calculation_method,
            profit_rate,
            unit_price  -- 新增：直接定价法的单价
        FROM project_partners
        WHERE project_id = NEW.project_id
        AND chain_id = NEW.chain_id
        ORDER BY level ASC
    LOOP
        -- 检查该合作方是否被手工修改过（已保留，跳过不插入）
        IF v_manually_modified_costs IS NOT NULL THEN
            IF EXISTS (
                SELECT 1
                FROM jsonb_array_elements(v_manually_modified_costs) AS elem
                WHERE (elem->>'partner_id')::UUID = v_project_partners.partner_id
                AND (elem->>'level')::INTEGER = v_project_partners.level
            ) THEN
                v_protected_count := v_protected_count + 1;
                RAISE NOTICE '⏭️  保护手工修改：level=%, 跳过重算', v_project_partners.level;
                CONTINUE;
            END IF;
        END IF;
        
        -- ✅ 每个level都从payable_cost（司机应收）开始计算
        v_base_amount := NEW.payable_cost;
        
        -- ✅ 根据计算方法计算应付金额（支持三种方法）
        IF v_project_partners.calculation_method = 'fixed_price' THEN
            -- 直接定价法：有效数量 × 单价（不依赖 payable_cost）
            IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 
               AND v_project_partners.unit_price IS NOT NULL AND v_project_partners.unit_price > 0 THEN
                v_payable_amount := v_effective_quantity * v_project_partners.unit_price;
            ELSE
                v_payable_amount := 0;
            END IF;
        ELSIF v_project_partners.calculation_method = 'profit' THEN
            -- P0-FIN-1 修复：利润 = 基础金额 + 利润率 × 有效数量（原为 × 装货重量）
            IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 THEN
                v_payable_amount := v_base_amount + (COALESCE(v_project_partners.profit_rate, 0) * v_effective_quantity);
            ELSE
                -- 有效数量缺失时不加价（原为 + 利润率）
                v_payable_amount := v_base_amount;
            END IF;
        ELSE
            -- 税点法（默认）：基础金额 / (1 - 税点)
            IF v_project_partners.tax_rate IS NOT NULL AND v_project_partners.tax_rate != 1 THEN
                v_payable_amount := v_base_amount / (1 - v_project_partners.tax_rate);
            ELSE
                v_payable_amount := v_base_amount;
            END IF;
        END IF;
        
        v_payable_amount := ROUND(v_payable_amount, 2);
        
        -- 插入新计算的记录
        INSERT INTO logistics_partner_costs (
            logistics_record_id,
            partner_id,
            level,
            base_amount,
            payable_amount,
            tax_rate,
            is_manually_modified
        ) VALUES (
            NEW.id,
            v_project_partners.partner_id,
            v_project_partners.level,
            v_base_amount,  -- 对于直接定价法，base_amount 仍然记录 payable_cost（用于参考）
            v_payable_amount,
            v_project_partners.tax_rate,
            false
        );
        
        v_recalc_count := v_recalc_count + 1;
    END LOOP;
    
    RAISE NOTICE '✅ 自动重算完成：保护%个手工值，重算%个合作方', v_protected_count, v_recalc_count;
    
    RETURN NEW;
END;
$function$;

CREATE OR REPLACE FUNCTION public.recalculate_costs_for_chain(p_project_id uuid, p_chain_id uuid)
 RETURNS integer
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_record_id UUID;
    v_updated_count INTEGER := 0;
    v_project_partners RECORD;
    v_base_amount NUMERIC;
    v_payable_amount NUMERIC;
    v_loading_weight NUMERIC;
    v_unloading_weight NUMERIC;
    v_effective_quantity NUMERIC; -- P0-FIN-1 修复：利润法按有效数量计价
BEGIN
    -- 遍历所有使用该链路的运单
    FOR v_record_id IN 
        SELECT id 
        FROM logistics_records 
        WHERE project_id = p_project_id AND chain_id = p_chain_id
    LOOP
        -- 获取运单的基础数据
        SELECT 
            current_cost + COALESCE(extra_cost, 0) as base,
            loading_weight,
            unloading_weight,
            COALESCE(NULLIF(effective_quantity, 0),
                public.get_effective_quantity_for_record_1120(loading_weight, unloading_weight, p_project_id, p_chain_id))
        INTO v_base_amount, v_loading_weight, v_unloading_weight, v_effective_quantity
        FROM logistics_records
        WHERE id = v_record_id;
        
        -- P0-FIN-3 修复：只删除系统计算的行（is_manually_modified=false），
        -- 手工修改过的成本行原样保留，不再“删光重建”把 manual 翻转成 auto
        DELETE FROM logistics_partner_costs
        WHERE logistics_record_id = v_record_id
          AND COALESCE(is_manually_modified, false) = false;
        
        -- 根据最新的 project_partners 配置重新计算
        FOR v_project_partners IN
            SELECT partner_id, level, tax_rate, calculation_method, profit_rate
            FROM project_partners
            WHERE project_id = p_project_id AND chain_id = p_chain_id
            ORDER BY level ASC
        LOOP
            -- P0-FIN-3 修复：该合作方已有手工修改值 → 跳过重算
            IF EXISTS (
                SELECT 1 FROM logistics_partner_costs lpc
                WHERE lpc.logistics_record_id = v_record_id
                  AND lpc.partner_id = v_project_partners.partner_id
                  AND lpc.level = v_project_partners.level
                  AND COALESCE(lpc.is_manually_modified, false) = true
            ) THEN
                CONTINUE;
            END IF;
            
            -- ❌ 系统自动计算
            IF v_project_partners.calculation_method = 'profit' THEN
                -- P0-FIN-1 修复：利润 = 基础金额 + 利润率 × 有效数量（原为 × 装货重量）
                IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 THEN
                    v_payable_amount := v_base_amount + (COALESCE(v_project_partners.profit_rate, 0) * v_effective_quantity);
                ELSE
                    -- 有效数量缺失时不加价（原为 + 利润率）
                    v_payable_amount := v_base_amount;
                END IF;
            ELSE
                IF v_project_partners.tax_rate IS NOT NULL AND v_project_partners.tax_rate != 1 THEN
                    v_payable_amount := v_base_amount / (1 - v_project_partners.tax_rate);
                ELSE
                    v_payable_amount := v_base_amount;
                END IF;
            END IF;
            
            INSERT INTO logistics_partner_costs (
                logistics_record_id, partner_id, level, base_amount, payable_amount, tax_rate, is_manually_modified, user_id
            ) VALUES (
                v_record_id, v_project_partners.partner_id, v_project_partners.level,
                v_base_amount, v_payable_amount, v_project_partners.tax_rate,
                FALSE, auth.uid()
            );
        END LOOP;
        
        v_updated_count := v_updated_count + 1;
    END LOOP;
    
    RETURN v_updated_count;
END;
$function$;

CREATE OR REPLACE FUNCTION public.recalculate_costs_for_chain_safe(p_project_id uuid, p_chain_id uuid, p_only_unpaid boolean DEFAULT true)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
DECLARE
    v_record_id UUID;
    v_updated_count INTEGER := 0;
    v_skipped_count INTEGER := 0;
    v_protected_count INTEGER := 0;
    v_total_count INTEGER := 0;
    v_project_partners RECORD;
    v_base_amount NUMERIC;
    v_payable_amount NUMERIC;
    v_loading_weight NUMERIC;
    v_unloading_weight NUMERIC;
    v_effective_quantity NUMERIC;  -- P0-FIN-1
    v_has_paid_status BOOLEAN;
    v_manually_modified_costs JSONB := NULL;  -- 每个运单的手动修改值
    v_manual_value NUMERIC;  -- ✅ 移到外部声明
    v_is_manual BOOLEAN;     -- ✅ 移到外部声明
BEGIN
    -- 遍历所有使用该链路的运单
    FOR v_record_id IN 
        SELECT id 
        FROM logistics_records 
        WHERE project_id = p_project_id 
          AND chain_id = p_chain_id
    LOOP
        v_total_count := v_total_count + 1;
        v_manually_modified_costs := NULL;  -- 重置为NULL，准备保存当前运单的手动值
        
        -- 检查是否有已付款的成本记录
        SELECT EXISTS (
            SELECT 1 FROM logistics_partner_costs
            WHERE logistics_record_id = v_record_id
              AND payment_status = 'Paid'
        ) INTO v_has_paid_status;
        
        -- 如果是安全模式且有已付款记录，跳过
        IF p_only_unpaid AND v_has_paid_status THEN
            v_skipped_count := v_skipped_count + 1;
            CONTINUE;
        END IF;
        
        -- ✅ 关键修复：保存该运单的手动修改成本
        SELECT json_agg(
            json_build_object(
                'partner_id', partner_id,
                'level', level,
                'payable_amount', payable_amount
            )
        )
        INTO v_manually_modified_costs
        FROM public.logistics_partner_costs
        WHERE logistics_record_id = v_record_id
        AND is_manually_modified = true;
        
        -- 获取运单基础数据
        SELECT 
            current_cost + COALESCE(extra_cost, 0) as base,
            loading_weight,
            unloading_weight,
            COALESCE(NULLIF(effective_quantity, 0), public.get_effective_quantity_for_record_1120(loading_weight, unloading_weight, p_project_id, p_chain_id))
        INTO v_base_amount, v_loading_weight, v_unloading_weight, v_effective_quantity
        FROM logistics_records
        WHERE id = v_record_id;
        
        -- 删除旧成本记录
        DELETE FROM logistics_partner_costs
        WHERE logistics_record_id = v_record_id;
        
        -- 重新计算并插入
        FOR v_project_partners IN
            SELECT 
                partner_id,
                level,
                tax_rate,
                calculation_method,
                profit_rate
            FROM project_partners
            WHERE project_id = p_project_id
              AND chain_id = p_chain_id
            ORDER BY level ASC
        LOOP
            -- 按系统规则计算
            IF v_project_partners.calculation_method = 'profit' THEN
                -- P0-FIN-1: 利润法必须乘有效数量（计车时有效数量=1），不能乘吨重
                IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 THEN
                    v_payable_amount := v_base_amount + (COALESCE(v_project_partners.profit_rate, 0) * v_effective_quantity);
                ELSE
                    v_payable_amount := v_base_amount;  -- 原为 + profit_rate，无有效数量时不加价
                END IF;
            ELSE
                IF v_project_partners.tax_rate IS NOT NULL AND v_project_partners.tax_rate != 1 THEN
                    v_payable_amount := v_base_amount / (1 - v_project_partners.tax_rate);
                ELSE
                    v_payable_amount := v_base_amount;
                END IF;
            END IF;
            
            -- ✅ 检查是否有手动修改的值
            v_manual_value := NULL;
            v_is_manual := false;
            
            IF v_manually_modified_costs IS NOT NULL THEN
                SELECT (elem->>'payable_amount')::NUMERIC
                INTO v_manual_value
                FROM jsonb_array_elements(v_manually_modified_costs) AS elem
                WHERE (elem->>'partner_id')::UUID = v_project_partners.partner_id
                AND (elem->>'level')::INTEGER = v_project_partners.level
                LIMIT 1;
                
                IF v_manual_value IS NOT NULL THEN
                    v_payable_amount := v_manual_value;
                    v_is_manual := true;
                    v_protected_count := v_protected_count + 1;
                END IF;
            END IF;
            
            -- 插入成本记录
            INSERT INTO logistics_partner_costs (
                logistics_record_id,
                partner_id,
                level,
                base_amount,
                payable_amount,
                tax_rate,
                user_id,
                is_manually_modified
            ) VALUES (
                v_record_id,
                v_project_partners.partner_id,
                v_project_partners.level,
                v_base_amount,
                v_payable_amount,
                v_project_partners.tax_rate,
                auth.uid(),
                v_is_manual
            );
        END LOOP;
        
        v_updated_count := v_updated_count + 1;
    END LOOP;
    
    RETURN json_build_object(
        'total_records', v_total_count,
        'updated_count', v_updated_count,
        'skipped_count', v_skipped_count,
        'protected_manual_costs', v_protected_count,
        'message', format('成功重算%s条运单，跳过%s条（已付款），保护%s个手动值', v_updated_count, v_skipped_count, v_protected_count)
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.recalculate_costs_for_chain_safe_1120(p_project_id uuid, p_chain_id uuid, p_only_unpaid boolean DEFAULT true)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
DECLARE
    v_record_id UUID;
    v_total_records INTEGER := 0;
    v_updated_records INTEGER := 0;
    v_skipped_records INTEGER := 0;
    v_protected_count INTEGER := 0;
    v_project_partners RECORD;
    v_base_amount NUMERIC;
    v_payable_amount NUMERIC;
    v_loading_weight NUMERIC;
    v_unloading_weight NUMERIC;
    v_effective_quantity NUMERIC;
    v_manually_modified_costs JSONB;
    v_record_status RECORD;
BEGIN
    -- 遍历所有使用该链路的运单
    FOR v_record_id IN 
        SELECT id 
        FROM logistics_records 
        WHERE project_id = p_project_id 
          AND chain_id = p_chain_id
    LOOP
        v_total_records := v_total_records + 1;
        
        -- ✅ 保护逻辑：只对【未付款 且 未开票 且 未收款】的运单重算
        SELECT 
            payment_status,
            invoice_status,
            receipt_status
        INTO v_record_status
        FROM logistics_records
        WHERE id = v_record_id;
        
        -- 如果是安全模式(p_only_unpaid=TRUE)，检查运单状态
        -- 不满足"未付款 且 未开票 且 未收款"的条件时，跳过重算
        IF p_only_unpaid AND (
            v_record_status.payment_status != 'Unpaid' 
            OR (v_record_status.invoice_status IS NOT NULL AND v_record_status.invoice_status != 'Uninvoiced')
            OR (v_record_status.receipt_status IS NOT NULL AND v_record_status.receipt_status = 'Received')
        ) THEN
            v_skipped_records := v_skipped_records + 1;
            CONTINUE;  -- 跳过该运单
        END IF;
        
        -- 通过检查，允许重算（状态：未付款 AND 未开票 AND 未收款）
        
        -- 保存所有手工修改的记录
        SELECT json_agg(
            json_build_object(
                'partner_id', partner_id,
                'level', level,
                'payable_amount', payable_amount
            )
        )
        INTO v_manually_modified_costs
        FROM logistics_partner_costs
        WHERE logistics_record_id = v_record_id
        AND is_manually_modified = true;
        
        -- 获取运单的基础数据
        SELECT 
            payable_cost,
            loading_weight,
            unloading_weight,
            effective_quantity
        INTO v_base_amount, v_loading_weight, v_unloading_weight, v_effective_quantity
        FROM logistics_records
        WHERE id = v_record_id;
        
        -- 如果有效数量为空或为0，重新计算
        IF v_effective_quantity IS NULL OR v_effective_quantity = 0 THEN
            v_effective_quantity := public.get_effective_quantity_for_record_1120(
                v_loading_weight,
                v_unloading_weight,
                p_project_id,
                p_chain_id
            );
        END IF;
        
        -- 删除旧的合作方成本记录（只删除系统计算的）
        DELETE FROM logistics_partner_costs
        WHERE logistics_record_id = v_record_id
        AND COALESCE(is_manually_modified, false) = false;
        
        -- 根据最新的 project_partners 配置重新计算
        FOR v_project_partners IN
            SELECT 
                partner_id,
                level,
                tax_rate,
                calculation_method,
                profit_rate,
                unit_price
            FROM project_partners
            WHERE project_id = p_project_id
              AND chain_id = p_chain_id
            ORDER BY level ASC
        LOOP
            -- 检查该合作方是否被手工修改过
            IF v_manually_modified_costs IS NOT NULL THEN
                IF EXISTS (
                    SELECT 1
                    FROM jsonb_array_elements(v_manually_modified_costs) AS elem
                    WHERE (elem->>'partner_id')::UUID = v_project_partners.partner_id
                    AND (elem->>'level')::INTEGER = v_project_partners.level
                ) THEN
                    v_protected_count := v_protected_count + 1;
                    CONTINUE;
                END IF;
            END IF;
            
            -- 根据计算方法计算应付金额
            IF v_project_partners.calculation_method = 'fixed_price' THEN
                -- 定价法
                IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 
                   AND v_project_partners.unit_price IS NOT NULL AND v_project_partners.unit_price > 0 THEN
                    v_payable_amount := v_effective_quantity * v_project_partners.unit_price;
                ELSE
                    v_payable_amount := 0;
                END IF;
            ELSIF v_project_partners.calculation_method = 'profit' THEN
                -- P0-FIN-1 修复：利润 = 基础金额 + 利润率 × 有效数量（原为 × 装货重量）
                IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 THEN
                    v_payable_amount := v_base_amount + (COALESCE(v_project_partners.profit_rate, 0) * v_effective_quantity);
                ELSE
                    -- 有效数量缺失时不加价（原为 + 利润率）
                    v_payable_amount := v_base_amount;
                END IF;
            ELSE
                -- 税点法
                IF v_project_partners.tax_rate IS NOT NULL AND v_project_partners.tax_rate != 1 THEN
                    v_payable_amount := v_base_amount / (1 - v_project_partners.tax_rate);
                ELSE
                    v_payable_amount := v_base_amount;
                END IF;
            END IF;
            
            v_payable_amount := ROUND(v_payable_amount, 2);
            
            -- 插入新的成本记录
            INSERT INTO logistics_partner_costs (
                logistics_record_id,
                partner_id,
                level,
                base_amount,
                payable_amount,
                tax_rate,
                is_manually_modified
            ) VALUES (
                v_record_id,
                v_project_partners.partner_id,
                v_project_partners.level,
                v_base_amount,
                v_payable_amount,
                v_project_partners.tax_rate,
                false
            );
        END LOOP;
        
        v_updated_records := v_updated_records + 1;
    END LOOP;
    
    RETURN json_build_object(
        'success', true,
        'total_records', v_total_records,
        'updated_records', v_updated_records,
        'skipped_records', v_skipped_records,
        'protected_count', v_protected_count,
        'message', format('总计 %s 条运单，更新 %s 条，跳过 %s 条（已付款/已开票/已收款），保护 %s 个手工值', 
            v_total_records, v_updated_records, v_skipped_records, v_protected_count)
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.batch_recalculate_partner_costs(p_record_ids uuid[])
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
DECLARE
    v_record_id UUID;
    v_total_count INTEGER := 0;
    v_updated_count INTEGER := 0;
    v_skipped_count INTEGER := 0;
    v_protected_count INTEGER := 0;
    v_project_partners RECORD;
    v_base_amount NUMERIC;
    v_payable_amount NUMERIC;
    v_loading_weight NUMERIC;
    v_unloading_weight NUMERIC;
    v_effective_quantity NUMERIC;  -- P0-FIN-1
    v_chain_id UUID;
    v_project_id UUID;
    v_manually_modified_costs JSONB;
    v_manual_value NUMERIC;
    v_is_manual BOOLEAN;
    v_has_paid_invoice BOOLEAN;
BEGIN
  IF NOT public.has_function_permission('finance.modify_cost') THEN
    RAISE EXCEPTION '权限不足：需要 finance.modify_cost 权限' USING ERRCODE = '42501';
  END IF;

    -- 权限检查
    IF NOT public.is_finance_operator_or_admin() THEN
        RETURN json_build_object(
            'success', false,
            'message', '权限不足：只有财务、操作员和管理员可以重算成本'
        );
    END IF;
    
    -- 遍历每个运单
    FOR v_record_id IN SELECT unnest(p_record_ids)
    LOOP
        v_total_count := v_total_count + 1;
        v_manually_modified_costs := NULL;
        
        -- 检查运单是否已付款或已开票
        SELECT 
            EXISTS (
                SELECT 1 FROM logistics_partner_costs
                WHERE logistics_record_id = v_record_id
                AND (payment_status = 'Paid' OR invoice_status = 'Invoiced')
            )
        INTO v_has_paid_invoice;
        
        -- 跳过已付款或已开票的运单
        IF v_has_paid_invoice THEN
            v_skipped_count := v_skipped_count + 1;
            RAISE NOTICE '⚠️  运单已付款或已开票，跳过重算';
            CONTINUE;
        END IF;
        
        -- ✅ 步骤1：保存所有手工修改的记录
        SELECT json_agg(
            json_build_object(
                'partner_id', partner_id,
                'level', level,
                'payable_amount', payable_amount
            )
        )
        INTO v_manually_modified_costs
        FROM logistics_partner_costs
        WHERE logistics_record_id = v_record_id
        AND is_manually_modified = true;
        
        IF v_manually_modified_costs IS NOT NULL THEN
            RAISE NOTICE '📌 保护手工修改：% 个记录', jsonb_array_length(v_manually_modified_costs);
        END IF;
        
        -- ✅ 步骤2：只删除is_manually_modified=false的记录
        DELETE FROM logistics_partner_costs
        WHERE logistics_record_id = v_record_id
        AND COALESCE(is_manually_modified, false) = false;
        
        -- 获取运单基础信息（使用payable_cost作为重算基础）
        SELECT 
            chain_id,
            project_id,
            payable_cost,  -- ✅ 使用payable_cost（司机应收合计）
            loading_weight,
            unloading_weight,
            COALESCE(NULLIF(effective_quantity, 0), public.get_effective_quantity_for_record_1120(loading_weight, unloading_weight, project_id, chain_id))
        INTO v_chain_id, v_project_id, v_base_amount, v_loading_weight, v_unloading_weight, v_effective_quantity
        FROM logistics_records
        WHERE id = v_record_id;
        
        IF v_chain_id IS NULL OR v_project_id IS NULL THEN
            v_skipped_count := v_skipped_count + 1;
            CONTINUE;
        END IF;
        
        -- （已在上面删除了系统计算的记录）
        
        -- ✅ 关键步骤2：重新计算所有合作方成本（每个level独立从payable_cost计算）
        FOR v_project_partners IN
            SELECT 
                partner_id,
                level,
                tax_rate,
                calculation_method,
                profit_rate
            FROM project_partners
            WHERE project_id = v_project_id
            AND chain_id = v_chain_id
            ORDER BY level ASC
        LOOP
            -- 检查该合作方是否被手工修改过（已保留，跳过不插入）
            IF v_manually_modified_costs IS NOT NULL THEN
                IF EXISTS (
                    SELECT 1
                    FROM jsonb_array_elements(v_manually_modified_costs) AS elem
                    WHERE (elem->>'partner_id')::UUID = v_project_partners.partner_id
                    AND (elem->>'level')::INTEGER = v_project_partners.level
                ) THEN
                    v_protected_count := v_protected_count + 1;
                    RAISE NOTICE '⏭️  保护手工修改：level=%, 跳过重算', v_project_partners.level;
                    CONTINUE;
                END IF;
            END IF;
            
            -- ✅ 每个level都独立从payable_cost（司机应收）开始计算
            v_base_amount := v_base_amount;  -- 使用payable_cost（已在外层赋值）
            
            -- 按规则计算应付金额
            IF v_project_partners.calculation_method = 'profit' THEN
                -- P0-FIN-1: 乘有效数量，而非吨重
                IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 THEN
                    v_payable_amount := v_base_amount + (COALESCE(v_project_partners.profit_rate, 0) * v_effective_quantity);
                ELSE
                    v_payable_amount := v_base_amount;
                END IF;
            ELSE
                IF v_project_partners.tax_rate IS NOT NULL AND v_project_partners.tax_rate != 1 THEN
                    v_payable_amount := v_base_amount / (1 - v_project_partners.tax_rate);
                ELSE
                    v_payable_amount := v_base_amount;
                END IF;
            END IF;
            
            v_payable_amount := ROUND(v_payable_amount, 2);
            
            -- 插入新的成本记录
            INSERT INTO logistics_partner_costs (
                logistics_record_id,
                partner_id,
                level,
                base_amount,
                payable_amount,
                tax_rate,
                is_manually_modified
            ) VALUES (
                v_record_id,
                v_project_partners.partner_id,
                v_project_partners.level,
                v_base_amount,  -- 都是payable_cost
                v_payable_amount,
                v_project_partners.tax_rate,
                false
            );
            
            -- ✅ 不更新v_base_amount，每个level都独立从payable_cost计算
        END LOOP;
        
        v_updated_count := v_updated_count + 1;
    END LOOP;
    
    RETURN json_build_object(
        'success', true,
        'message', format('批量重算完成：总计%s条，成功%s条，跳过%s条，保护手工值%s个', 
            v_total_count, v_updated_count, v_skipped_count, v_protected_count),
        'total_count', v_total_count,
        'updated_count', v_updated_count,
        'skipped_count', v_skipped_count,
        'protected_count', v_protected_count
    );
    
EXCEPTION WHEN SQLSTATE '42501' THEN RAISE; WHEN OTHERS THEN
    RETURN json_build_object(
        'success', false,
        'message', '批量重算失败: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.batch_recalculate_partner_costs_1120(p_record_ids uuid[])
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
DECLARE
    v_record_id UUID;
    v_total_count INTEGER := 0;
    v_updated_count INTEGER := 0;
    v_skipped_count INTEGER := 0;
    v_protected_count INTEGER := 0;
    v_project_partners RECORD;
    v_base_amount NUMERIC;
    v_payable_amount NUMERIC;
    v_loading_weight NUMERIC;
    v_unloading_weight NUMERIC;
    v_effective_quantity NUMERIC;  -- 新增：有效数量
    v_chain_id UUID;
    v_project_id UUID;
    v_manually_modified_costs JSONB;
    v_manual_value NUMERIC;
    v_is_manual BOOLEAN;
    v_record_status RECORD;  -- 改为 RECORD 类型，包含 payment_status, invoice_status, receipt_status
BEGIN
  IF NOT public.has_function_permission('finance.modify_cost') THEN
    RAISE EXCEPTION '权限不足：需要 finance.modify_cost 权限' USING ERRCODE = '42501';
  END IF;

    -- 遍历每个运单ID
    FOREACH v_record_id IN ARRAY p_record_ids
    LOOP
        v_total_count := v_total_count + 1;
        
        -- ✅ 保护逻辑：只对【未付款 且 未开票 且 未收款】的运单重算
        -- 检查运单状态
        SELECT 
            payment_status,
            invoice_status,
            receipt_status
        INTO v_record_status
        FROM logistics_records
        WHERE id = v_record_id;
        
        -- 如果不满足"未付款 且 未开票 且 未收款"的条件，跳过重算
        -- 即：已付款 OR 已开票 OR 已收款 → 跳过
        IF v_record_status.payment_status != 'Unpaid' 
           OR (v_record_status.invoice_status IS NOT NULL AND v_record_status.invoice_status != 'Uninvoiced')
           OR (v_record_status.receipt_status IS NOT NULL AND v_record_status.receipt_status = 'Received') THEN
            v_skipped_count := v_skipped_count + 1;
            CONTINUE;  -- 跳过该运单
        END IF;
        
        -- 通过上述检查，说明运单状态为：未付款 AND 未开票 AND 未收款 → 允许重算
        
        -- ✅ 步骤1：保存所有手工修改的记录
        SELECT json_agg(
            json_build_object(
                'partner_id', partner_id,
                'level', level,
                'payable_amount', payable_amount
            )
        )
        INTO v_manually_modified_costs
        FROM logistics_partner_costs
        WHERE logistics_record_id = v_record_id
        AND is_manually_modified = true;
        
        IF v_manually_modified_costs IS NOT NULL THEN
            RAISE NOTICE '📌 保护手工修改：% 个记录', jsonb_array_length(v_manually_modified_costs);
        END IF;
        
        -- ✅ 步骤2：只删除is_manually_modified=false的记录
        DELETE FROM logistics_partner_costs
        WHERE logistics_record_id = v_record_id
        AND COALESCE(is_manually_modified, false) = false;
        
        -- 获取运单基础信息（使用payable_cost作为重算基础）
        SELECT 
            chain_id,
            project_id,
            payable_cost,  -- ✅ 使用payable_cost（司机应收合计）
            loading_weight,
            unloading_weight,
            effective_quantity  -- 新增：获取有效数量
        INTO v_chain_id, v_project_id, v_base_amount, v_loading_weight, v_unloading_weight, v_effective_quantity
        FROM logistics_records
        WHERE id = v_record_id;
        
        IF v_chain_id IS NULL OR v_project_id IS NULL THEN
            v_skipped_count := v_skipped_count + 1;
            CONTINUE;
        END IF;
        
        -- 如果有效数量为空，重新计算
        IF v_effective_quantity IS NULL OR v_effective_quantity = 0 THEN
            v_effective_quantity := public.get_effective_quantity_for_record_1120(
                v_loading_weight,
                v_unloading_weight,
                v_project_id,
                v_chain_id
            );
        END IF;
        
        -- ✅ 关键步骤3：重新计算所有合作方成本（每个level独立计算）
        FOR v_project_partners IN
            SELECT 
                partner_id,
                level,
                tax_rate,
                calculation_method,
                profit_rate,
                unit_price  -- 新增：直接定价法的单价
            FROM project_partners
            WHERE project_id = v_project_id
            AND chain_id = v_chain_id
            ORDER BY level ASC
        LOOP
            -- 检查该合作方是否被手工修改过（已保留，跳过不插入）
            IF v_manually_modified_costs IS NOT NULL THEN
                IF EXISTS (
                    SELECT 1
                    FROM jsonb_array_elements(v_manually_modified_costs) AS elem
                    WHERE (elem->>'partner_id')::UUID = v_project_partners.partner_id
                    AND (elem->>'level')::INTEGER = v_project_partners.level
                ) THEN
                    v_protected_count := v_protected_count + 1;
                    RAISE NOTICE '⏭️  保护手工修改：level=%, 跳过重算', v_project_partners.level;
                    CONTINUE;
                END IF;
            END IF;
            
            -- ✅ 每个level都独立从payable_cost（司机应收）开始计算
            v_base_amount := v_base_amount;  -- 使用payable_cost（已在外层赋值）
            
            -- ✅ 根据计算方法计算应付金额（支持三种方法）
            IF v_project_partners.calculation_method = 'fixed_price' THEN
                -- 直接定价法：有效数量 × 单价
                IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 
                   AND v_project_partners.unit_price IS NOT NULL AND v_project_partners.unit_price > 0 THEN
                    v_payable_amount := v_effective_quantity * v_project_partners.unit_price;
                ELSE
                    v_payable_amount := 0;
                END IF;
            ELSIF v_project_partners.calculation_method = 'profit' THEN
                -- P0-FIN-1 修复：利润 = 基础金额 + 利润率 × 有效数量（原为 × 装货重量）
                IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 THEN
                    v_payable_amount := v_base_amount + (COALESCE(v_project_partners.profit_rate, 0) * v_effective_quantity);
                ELSE
                    -- 有效数量缺失时不加价（原为 + 利润率）
                    v_payable_amount := v_base_amount;
                END IF;
            ELSE
                -- 税点法（默认）：基础金额 / (1 - 税点)
                IF v_project_partners.tax_rate IS NOT NULL AND v_project_partners.tax_rate != 1 THEN
                    v_payable_amount := v_base_amount / (1 - v_project_partners.tax_rate);
                ELSE
                    v_payable_amount := v_base_amount;
                END IF;
            END IF;
            
            v_payable_amount := ROUND(v_payable_amount, 2);
            
            -- 插入新的成本记录
            INSERT INTO logistics_partner_costs (
                logistics_record_id,
                partner_id,
                level,
                base_amount,
                payable_amount,
                tax_rate,
                is_manually_modified
            ) VALUES (
                v_record_id,
                v_project_partners.partner_id,
                v_project_partners.level,
                v_base_amount,  -- 对于直接定价法，base_amount 仍然记录 payable_cost（用于参考）
                v_payable_amount,
                v_project_partners.tax_rate,
                false
            );
            
            -- ✅ 不更新v_base_amount，每个level都独立从payable_cost计算
        END LOOP;
        
        v_updated_count := v_updated_count + 1;
    END LOOP;
    
    RETURN json_build_object(
        'success', true,
        'message', format('批量重算完成：总计%s条，成功%s条，跳过%s条，保护手工值%s个', 
            v_total_count, v_updated_count, v_skipped_count, v_protected_count),
        'total_count', v_total_count,
        'updated_count', v_updated_count,
        'skipped_count', v_skipped_count,
        'protected_count', v_protected_count
    );
    
EXCEPTION WHEN SQLSTATE '42501' THEN RAISE; WHEN OTHERS THEN
    RETURN json_build_object(
        'success', false,
        'message', '批量重算失败: ' || SQLERRM
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.modify_logistics_record_chain_with_recalc(p_record_id uuid, p_chain_name text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
DECLARE
    v_can_access BOOLEAN;
    v_project_id UUID;
    v_chain_id UUID;
    v_old_chain_name TEXT;
    v_payment_status TEXT;
    v_invoice_status TEXT;
    v_project_partners RECORD;
    v_base_amount NUMERIC;
    v_payable_amount NUMERIC;
    v_loading_weight NUMERIC;
    v_unloading_weight NUMERIC;
    v_effective_quantity NUMERIC;  -- P0-FIN-1
    v_inserted_count INTEGER := 0;
    v_protected_count INTEGER := 0;
    v_manually_modified_costs JSONB;
    v_manual_value NUMERIC;  -- ✅ 移到外部声明
    v_is_manual BOOLEAN;     -- ✅ 移到外部声明
BEGIN
    -- 权限检查
    v_can_access := public.is_finance_operator_or_admin();
    
    IF NOT v_can_access THEN
        RETURN json_build_object(
            'success', false,
            'message', '权限不足：只有财务、操作员和管理员可以修改合作链路'
        );
    END IF;
    
    -- 获取运单信息
    SELECT 
        lr.project_id, 
        pc.chain_name,
        lr.current_cost + COALESCE(lr.extra_cost, 0),
        lr.loading_weight,
        lr.unloading_weight,
        lr.payment_status,
        lr.invoice_status
    INTO 
        v_project_id, 
        v_old_chain_name, 
        v_base_amount,
        v_loading_weight,
        v_unloading_weight,
        v_payment_status,
        v_invoice_status
    FROM public.logistics_records lr
    LEFT JOIN public.partner_chains pc ON lr.chain_id = pc.id
    WHERE lr.id = p_record_id;
    
    IF v_project_id IS NULL THEN
        RETURN json_build_object(
            'success', false,
            'message', '运单记录不存在'
        );
    END IF;

    
    -- 检查支付状态
    IF v_payment_status != 'Unpaid' THEN
        RETURN json_build_object(
            'success', false,
            'message', '只有未支付状态的运单才能修改合作链路'
        );
    END IF;
    
    -- 检查开票状态
    IF v_invoice_status IS NOT NULL AND v_invoice_status != 'Uninvoiced' THEN
        RETURN json_build_object(
            'success', false,
            'message', '只有未开票状态的运单才能修改合作链路'
        );
    END IF;
    
    -- 查找新的合作链路ID
    SELECT id INTO v_chain_id
    FROM public.partner_chains
    WHERE project_id = v_project_id
    AND chain_name = p_chain_name
    LIMIT 1;
    
    IF v_chain_id IS NULL THEN
        RETURN json_build_object(
            'success', false,
            'message', '指定的合作链路不存在'
        );
    END IF;
    -- P0-FIN-1: 计算有效数量（计车=1），利润法以此为准
    SELECT COALESCE(NULLIF(effective_quantity, 0),
                  public.get_effective_quantity_for_record_1120(loading_weight, unloading_weight, v_project_id, v_chain_id))
    INTO v_effective_quantity
    FROM public.logistics_records
    WHERE id = p_record_id;
    
    -- ✅ 关键修复：保存所有手动修改的成本（按partner_id + level匹配）
    SELECT json_agg(
        json_build_object(
            'partner_id', partner_id,
            'level', level,
            'payable_amount', payable_amount
        )
    )
    INTO v_manually_modified_costs
    FROM public.logistics_partner_costs
    WHERE logistics_record_id = p_record_id
    AND is_manually_modified = true;
    
    RAISE NOTICE '📌 保存手动修改的成本：%', COALESCE(jsonb_array_length(v_manually_modified_costs), 0);
    
    -- 删除旧成本记录
    DELETE FROM public.logistics_partner_costs
    WHERE logistics_record_id = p_record_id;
    
    -- 更新链路
    UPDATE public.logistics_records
    SET 
        chain_id = v_chain_id,
        updated_at = NOW()
    WHERE id = p_record_id;
    
    -- 重新计算并插入合作方成本
    FOR v_project_partners IN
        SELECT 
            pp.partner_id,
            pp.level,
            pp.calculation_method,
            pp.tax_rate,
            pp.profit_rate
        FROM public.project_partners pp
        WHERE pp.project_id = v_project_id
        AND pp.chain_id = v_chain_id
        ORDER BY pp.level ASC
    LOOP
        -- 初始值：按系统规则计算
        IF v_project_partners.calculation_method = 'profit' THEN
            -- P0-FIN-1: 乘有效数量，而非吨重
            IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 THEN
                v_payable_amount := v_base_amount + (COALESCE(v_project_partners.profit_rate, 0) * v_effective_quantity);
            ELSE
                v_payable_amount := v_base_amount;
            END IF;
        ELSE
            -- 税点法
            IF v_project_partners.tax_rate IS NOT NULL AND v_project_partners.tax_rate != 1 THEN
                v_payable_amount := v_base_amount / (1 - v_project_partners.tax_rate);
            ELSE
                v_payable_amount := v_base_amount;
            END IF;
        END IF;
        
        -- ✅ 关键修复：检查该合作方是否有手动修改的值
        v_manual_value := NULL;
        v_is_manual := false;
        
        IF v_manually_modified_costs IS NOT NULL THEN
            SELECT (elem->>'payable_amount')::NUMERIC
            INTO v_manual_value
            FROM jsonb_array_elements(v_manually_modified_costs) AS elem
            WHERE (elem->>'partner_id')::UUID = v_project_partners.partner_id
            AND (elem->>'level')::INTEGER = v_project_partners.level
            LIMIT 1;
            
            IF v_manual_value IS NOT NULL THEN
                v_payable_amount := v_manual_value;
                v_is_manual := true;
                v_protected_count := v_protected_count + 1;
                RAISE NOTICE '✅ 保护手动值：合作方(level=%) 恢复为 ¥%', v_project_partners.level, v_manual_value;
            END IF;
        END IF;
        
        -- 插入成本记录
        INSERT INTO public.logistics_partner_costs (
            logistics_record_id,
            partner_id,
            level,
            base_amount,
            payable_amount,
            tax_rate,
            user_id,
            is_manually_modified
        ) VALUES (
            p_record_id,
            v_project_partners.partner_id,
            v_project_partners.level,
            v_base_amount,
            v_payable_amount,
            v_project_partners.tax_rate,
            auth.uid(),
            v_is_manual  -- ✅ 保持手动修改标记
        );
        
        v_inserted_count := v_inserted_count + 1;
    END LOOP;
    
    RETURN json_build_object(
        'success', true,
        'message', format('链路修改成功，重算%s个合作方，保护%s个手动值', v_inserted_count, v_protected_count),
        'record_id', p_record_id,
        'old_chain_name', v_old_chain_name,
        'new_chain_name', p_chain_name,
        'recalculated_partners', v_inserted_count,
        'protected_manual_costs', v_protected_count
    );
END;
$function$;

CREATE OR REPLACE FUNCTION public.modify_logistics_record_chain_with_recalc_1126(p_record_id uuid, p_chain_name text)
 RETURNS json
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public', 'auth'
AS $function$
DECLARE
    v_project_id UUID;
    v_chain_id UUID;
    v_old_chain_name TEXT;
    v_payment_status TEXT;
    v_invoice_status TEXT;
    v_project_partners RECORD;
    v_base_amount NUMERIC;
    v_payable_amount NUMERIC;
    v_loading_weight NUMERIC;
    v_unloading_weight NUMERIC;
    v_effective_quantity NUMERIC;  -- P0-FIN-1
    v_inserted_count INTEGER := 0;
    v_protected_count INTEGER := 0;
    v_manually_modified_costs JSONB;
    v_manual_value NUMERIC;
    v_is_manual BOOLEAN;
BEGIN
    -- ✅ 使用统一权限系统检查权限（替代硬编码的 is_finance_operator_or_admin()）
    IF NOT public.has_function_permission('data.modify_chain') THEN
        RETURN json_build_object(
            'success', false,
            'message', '权限不足：您没有修改合作链路的权限。请联系管理员在权限管理中分配 "data.modify_chain" 权限。'
        );
    END IF;
    
    -- 获取运单信息
    SELECT 
        lr.project_id, 
        pc.chain_name,
        lr.current_cost + COALESCE(lr.extra_cost, 0),
        lr.loading_weight,
        lr.unloading_weight,
        lr.payment_status,
        lr.invoice_status
    INTO 
        v_project_id, 
        v_old_chain_name, 
        v_base_amount,
        v_loading_weight,
        v_unloading_weight,
        v_payment_status,
        v_invoice_status
    FROM public.logistics_records lr
    LEFT JOIN public.partner_chains pc ON lr.chain_id = pc.id
    WHERE lr.id = p_record_id;
    
    IF v_project_id IS NULL THEN
        RETURN json_build_object(
            'success', false,
            'message', '运单记录不存在'
        );
    END IF;

    
    -- 检查支付状态
    IF v_payment_status != 'Unpaid' THEN
        RETURN json_build_object(
            'success', false,
            'message', '只有未支付状态的运单才能修改合作链路'
        );
    END IF;
    
    -- 检查开票状态
    IF v_invoice_status IS NOT NULL AND v_invoice_status != 'Uninvoiced' THEN
        RETURN json_build_object(
            'success', false,
            'message', '只有未开票状态的运单才能修改合作链路'
        );
    END IF;
    
    -- 查找新的合作链路ID
    SELECT id INTO v_chain_id
    FROM public.partner_chains
    WHERE project_id = v_project_id
    AND chain_name = p_chain_name
    LIMIT 1;
    
    IF v_chain_id IS NULL THEN
        RETURN json_build_object(
            'success', false,
            'message', '指定的合作链路不存在'
        );
    END IF;
    -- P0-FIN-1: 计算有效数量（计车=1），利润法以此为准
    SELECT COALESCE(NULLIF(effective_quantity, 0),
                  public.get_effective_quantity_for_record_1120(loading_weight, unloading_weight, v_project_id, v_chain_id))
    INTO v_effective_quantity
    FROM public.logistics_records
    WHERE id = p_record_id;
    
    -- ✅ 关键修复：保存所有手动修改的成本（按partner_id + level匹配）
    SELECT json_agg(
        json_build_object(
            'partner_id', partner_id,
            'level', level,
            'payable_amount', payable_amount
        )
    )
    INTO v_manually_modified_costs
    FROM public.logistics_partner_costs
    WHERE logistics_record_id = p_record_id
    AND is_manually_modified = true;
    
    RAISE NOTICE '📌 保存手动修改的成本：%', COALESCE(jsonb_array_length(v_manually_modified_costs), 0);
    
    -- 删除旧成本记录
    DELETE FROM public.logistics_partner_costs
    WHERE logistics_record_id = p_record_id;
    
    -- 更新链路
    UPDATE public.logistics_records
    SET 
        chain_id = v_chain_id,
        updated_at = NOW()
    WHERE id = p_record_id;
    
    -- 重新计算并插入合作方成本
    FOR v_project_partners IN
        SELECT 
            pp.partner_id,
            pp.level,
            pp.calculation_method,
            pp.tax_rate,
            pp.profit_rate
        FROM public.project_partners pp
        WHERE pp.project_id = v_project_id
        AND pp.chain_id = v_chain_id
        ORDER BY pp.level ASC
    LOOP
        -- 初始值：按系统规则计算
        IF v_project_partners.calculation_method = 'profit' THEN
            -- P0-FIN-1: 乘有效数量，而非吨重
            IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 THEN
                v_payable_amount := v_base_amount + (COALESCE(v_project_partners.profit_rate, 0) * v_effective_quantity);
            ELSE
                v_payable_amount := v_base_amount;
            END IF;
        ELSE
            -- 税点法
            IF v_project_partners.tax_rate IS NOT NULL AND v_project_partners.tax_rate != 1 THEN
                v_payable_amount := v_base_amount / (1 - v_project_partners.tax_rate);
            ELSE
                v_payable_amount := v_base_amount;
            END IF;
        END IF;
        
        -- ✅ 关键修复：检查该合作方是否有手动修改的值
        v_manual_value := NULL;
        v_is_manual := false;
        
        IF v_manually_modified_costs IS NOT NULL THEN
            SELECT (elem->>'payable_amount')::NUMERIC
            INTO v_manual_value
            FROM jsonb_array_elements(v_manually_modified_costs) AS elem
            WHERE (elem->>'partner_id')::UUID = v_project_partners.partner_id
            AND (elem->>'level')::INTEGER = v_project_partners.level
            LIMIT 1;
            
            IF v_manual_value IS NOT NULL THEN
                v_payable_amount := v_manual_value;
                v_is_manual := true;
                v_protected_count := v_protected_count + 1;
                RAISE NOTICE '✅ 保护手动值：合作方(level=%) 恢复为 ¥%', v_project_partners.level, v_manual_value;
            END IF;
        END IF;
        
        -- 插入成本记录
        INSERT INTO public.logistics_partner_costs (
            logistics_record_id,
            partner_id,
            level,
            base_amount,
            payable_amount,
            tax_rate,
            user_id,
            is_manually_modified
        ) VALUES (
            p_record_id,
            v_project_partners.partner_id,
            v_project_partners.level,
            v_base_amount,
            v_payable_amount,
            v_project_partners.tax_rate,
            auth.uid(),
            v_is_manual
        );
        
        v_inserted_count := v_inserted_count + 1;
    END LOOP;
    
    RETURN json_build_object(
        'success', true,
        'message', format('链路修改成功，重算%s个合作方，保护%s个手动值', v_inserted_count, v_protected_count),
        'record_id', p_record_id,
        'old_chain_name', v_old_chain_name,
        'new_chain_name', p_chain_name,
        'recalculated_partners', v_inserted_count,
        'protected_manual_costs', v_protected_count
    );
END;
$function$;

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
    v_client_total NUMERIC;   -- P0-FIN-2: 前端申报总额
    v_server_total NUMERIC;   -- P0-FIN-2: 后端按明细重算总额
    v_detail_count INTEGER;   -- P0-FIN-2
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
            v_partner_costs := COALESCE(v_sheet->'partner_costs', '[]'::jsonb);

            -- P0-FIN-2: 服务端按明细行的 payable_amount 重算总额，不信任前端 total_invoiceable
            v_client_total := COALESCE((v_sheet->>'total_invoiceable')::decimal, 0);
            SELECT COALESCE(SUM(lpc.payable_amount), 0), COUNT(*)
            INTO v_server_total, v_detail_count
            FROM public.logistics_partner_costs lpc
            WHERE lpc.id = ANY (
                ARRAY(SELECT (elem->>'id')::uuid FROM jsonb_array_elements(v_partner_costs) elem)
            );

            IF ABS(v_server_total - v_client_total) > 0.01 THEN
                RAISE WARNING '开票申请总额校验：前端申报 % 与明细重算 % 偏差超过 0.01（合作方 %），已改用后端重算值入库',
                    v_client_total, v_server_total, v_sheet->>'invoicing_partner_full_name';
            END IF;

            v_request_number := public.generate_invoice_request_number();

            v_remarks := format('%s申请开票共%s条运单金额¥%s',
                v_sheet->>'invoicing_partner_full_name',
                v_sheet->>'record_count',
                ROUND(v_server_total, 2)  -- P0-FIN-2: 以后端重算值为准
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
                v_server_total,  -- P0-FIN-2: 以后端按明细重算的总额写入
                (v_sheet->>'record_count')::integer,
                auth.uid(),
                v_remarks
            ) RETURNING id INTO v_request_id;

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
                'total_amount', v_server_total,  -- P0-FIN-2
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

-- =============================================================================
-- 自检：函数存在性 / 函数体关键片段断言（不通过即中断，便于 apply 时立刻发现打错函数名）
-- =============================================================================
DO $$
DECLARE
    v_expected text[] := ARRAY[
        'public.auto_recalc_on_payable_cost_change()',
        'public.auto_recalc_on_payable_cost_change_1120()',
        'public.recalculate_costs_for_chain(uuid,uuid)',
        'public.recalculate_costs_for_chain_safe(uuid,uuid,boolean)',
        'public.recalculate_costs_for_chain_safe_1120(uuid,uuid,boolean)',
        'public.batch_recalculate_partner_costs(uuid[])',
        'public.batch_recalculate_partner_costs_1120(uuid[])',
        'public.modify_logistics_record_chain_with_recalc(uuid,text)',
        'public.modify_logistics_record_chain_with_recalc_1126(uuid,text)',
        'public.save_invoice_request_1126(jsonb)'
    ];
    v_sig text;
    v_bad text[] := ARRAY[]::text[];
BEGIN
    FOREACH v_sig IN ARRAY v_expected LOOP
        IF to_regprocedure(v_sig) IS NULL THEN
            v_bad := v_bad || v_sig;
        END IF;
    END LOOP;
    IF array_length(v_bad, 1) > 0 THEN
        RAISE EXCEPTION 'P0 自检失败：以下函数不存在或签名不符 %', v_bad;
    END IF;

    -- P0-FIN-1：不允许任何受管函数仍用装货重量乘利润率
    IF EXISTS (
        SELECT 1 FROM pg_proc
        WHERE pronamespace = 'public'::regnamespace
          AND proname IN ('auto_recalc_on_payable_cost_change','auto_recalc_on_payable_cost_change_1120',
                          'recalculate_costs_for_chain','recalculate_costs_for_chain_safe',
                          'recalculate_costs_for_chain_safe_1120','batch_recalculate_partner_costs',
                          'batch_recalculate_partner_costs_1120','modify_logistics_record_chain_with_recalc',
                          'modify_logistics_record_chain_with_recalc_1126')
          AND prosrc LIKE '%profit_rate, 0) * v_loading_weight%'
    ) THEN
        RAISE EXCEPTION 'P0-FIN-1 自检失败：仍存在 profit_rate * v_loading_weight';
    END IF;

    -- P0-FIN-2：开票函数必须按明细重算
    IF NOT EXISTS (
        SELECT 1 FROM pg_proc
        WHERE pronamespace = 'public'::regnamespace AND proname = 'save_invoice_request_1126'
          AND prosrc LIKE '%v_server_total%'
    ) THEN
        RAISE EXCEPTION 'P0-FIN-2 自检失败：save_invoice_request_1126 未按明细重算总额';
    END IF;

    -- P0-FIN-3：重算函数不得删光 manual 行
    IF NOT EXISTS (
        SELECT 1 FROM pg_proc
        WHERE pronamespace = 'public'::regnamespace AND proname = 'recalculate_costs_for_chain'
          AND prosrc LIKE '%COALESCE(is_manually_modified, false) = false%'
    ) THEN
        RAISE EXCEPTION 'P0-FIN-3 自检失败：recalculate_costs_for_chain 仍会删除手工记录';
    END IF;

    RAISE NOTICE 'P0 自检通过：10 个函数已就位，P0-FIN-1/2/3 关键片段均已生效';
END $$;
