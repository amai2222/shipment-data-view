-- ============================================================================
-- 项目保存/修改函数的权限守卫（2026-12-12 补充）
--
-- 2026-12-14 改写原因：
--   原文件用 pg_get_functiondef() 取出线上函数体，再用 replace() 在锚点行前
--   插入权限判断，最后 EXECUTE 整段 CREATE。这样做只能在「函数已存在且函数
--   体与当年生产一致」的库上执行；空库重放时 pg_proc 查不到函数，d 为 NULL，
--   position() 直接报错，迁移链断裂。
--   现改为两个显式 CREATE OR REPLACE FUNCTION，函数体取自：
--     · save_project_with_chains_fixed  → 20251120_create_save_project_with_chains_fixed.sql:8-154
--     · update_project_chains_incremental → 20251120_fix_update_project_chains_add_unit_price.sql:9-190
--   并在两个函数体第一个 RAISE NOTICE 之前插入同一段权限判断，语义与原
--   overlay 补丁完全一致（仅内部人员或车队长可执行）。
--
-- 幂等性：CREATE OR REPLACE + 相同签名，重复执行覆盖同名函数，无副作用。
-- 注意：函数体内调用 public.is_internal_user()，该函数若未部署会在运行时
--       报 undefined_function（建函数时不校验），部署前需确认其存在。
-- ============================================================================

CREATE OR REPLACE FUNCTION public.save_project_with_chains_fixed(
    project_id_in UUID,
    project_data JSONB,
    chains_data JSONB[]
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
    v_project_id UUID;
    v_chain JSONB;
    v_chain_id UUID;
    v_partner JSONB;
    i INTEGER;
BEGIN
    RAISE NOTICE '========================================';
    -- 权限校验：仅内部人员或车队长可以保存项目（2026-12-12 补充）
    IF NOT (public.is_internal_user()
          OR EXISTS (SELECT 1 FROM public.profiles pr WHERE pr.id = auth.uid() AND pr.role::text = 'fleet_manager')) THEN
        RAISE EXCEPTION '权限不足：仅内部人员或车队长可以保存项目';
    END IF;
    RAISE NOTICE '开始保存项目';
    RAISE NOTICE '========================================';
    
    -- 插入或更新项目
    IF project_id_in IS NULL THEN
        -- 新建项目
        INSERT INTO public.projects (
            name,
            start_date,
            end_date,
            manager,
            loading_address,
            unloading_address,
            finance_manager,
            planned_total_tons,
            project_status,
            cargo_type,
            effective_quantity_type,
            user_id
        ) VALUES (
            project_data->>'name',
            (project_data->>'start_date')::DATE,
            (project_data->>'end_date')::DATE,
            project_data->>'manager',
            project_data->>'loading_address',
            project_data->>'unloading_address',
            project_data->>'finance_manager',
            (project_data->>'planned_total_tons')::NUMERIC,
            project_data->>'project_status',
            project_data->>'cargo_type',
            COALESCE((project_data->>'effective_quantity_type')::public.effective_quantity_type, 'min_value'::public.effective_quantity_type),
            auth.uid()
        )
        RETURNING id INTO v_project_id;
        
        RAISE NOTICE '✓ 新建项目成功: %', v_project_id;
    ELSE
        -- 更新现有项目
        v_project_id := project_id_in;
        
        UPDATE public.projects
        SET 
            name = project_data->>'name',
            start_date = (project_data->>'start_date')::DATE,
            end_date = (project_data->>'end_date')::DATE,
            manager = project_data->>'manager',
            loading_address = project_data->>'loading_address',
            unloading_address = project_data->>'unloading_address',
            finance_manager = project_data->>'finance_manager',
            planned_total_tons = (project_data->>'planned_total_tons')::NUMERIC,
            project_status = project_data->>'project_status',
            cargo_type = project_data->>'cargo_type',
            effective_quantity_type = COALESCE(
                (project_data->>'effective_quantity_type')::public.effective_quantity_type,
                'min_value'::public.effective_quantity_type
            ),
            updated_at = NOW()
        WHERE id = v_project_id;
        
        RAISE NOTICE '✓ 更新项目成功: %', v_project_id;
    END IF;
    
    -- 保存链路和合作方
    FOREACH v_chain IN ARRAY chains_data
    LOOP
        -- 插入链路
        INSERT INTO public.partner_chains (
            project_id,
            chain_name,
            description,
            is_default,
            billing_type_id,
            user_id
        ) VALUES (
            v_project_id,
            v_chain->>'chain_name',
            COALESCE(v_chain->>'description', ''),
            COALESCE((v_chain->>'is_default')::BOOLEAN, FALSE),
            COALESCE((v_chain->>'billing_type_id')::BIGINT, 1),
            auth.uid()
        )
        RETURNING id INTO v_chain_id;
        
        RAISE NOTICE '✓ 新增链路: % (ID: %)', v_chain->>'chain_name', v_chain_id;
        
        -- 插入合作方配置（包含 unit_price）
        FOR i IN 0..jsonb_array_length(v_chain->'partners')-1
        LOOP
            v_partner := v_chain->'partners'->i;
            
            INSERT INTO public.project_partners (
                project_id,
                chain_id,
                partner_id,
                level,
                tax_rate,
                calculation_method,
                profit_rate,
                unit_price,  -- ✅ 添加 unit_price 字段
                user_id
            ) VALUES (
                v_project_id,
                v_chain_id,
                (v_partner->>'partner_id')::UUID,
                (v_partner->>'level')::INTEGER,
                COALESCE((v_partner->>'tax_rate')::NUMERIC, 0),
                COALESCE(v_partner->>'calculation_method', 'tax'),
                COALESCE((v_partner->>'profit_rate')::NUMERIC, 0),
                COALESCE((v_partner->>'unit_price')::NUMERIC, 0),  -- ✅ 添加 unit_price 值
                auth.uid()
            );
        END LOOP;
        
        RAISE NOTICE '  ✓ 插入 % 个合作方配置', jsonb_array_length(v_chain->'partners');
    END LOOP;
    
    RAISE NOTICE '========================================';
    RAISE NOTICE '项目保存完成';
    RAISE NOTICE '========================================';
    
    RETURN jsonb_build_object(
        'success', true,
        'project_id', v_project_id,
        'message', '项目保存成功'
    );
END;
$$;

COMMENT ON FUNCTION public.save_project_with_chains_fixed IS '保存项目及其链路和合作方配置（支持 unit_price 字段）- 用于新建和编辑项目';

CREATE OR REPLACE FUNCTION public.update_project_chains_incremental(
    p_project_id UUID,
    p_project_data JSONB,
    p_changed_chains JSONB[],
    p_deleted_chain_ids UUID[] DEFAULT ARRAY[]::UUID[]
)
RETURNS JSONB
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $$
DECLARE
    v_chain JSONB;
    v_chain_id UUID;
    v_partner JSONB;
    v_updated_chains INTEGER := 0;
    v_deleted_chains INTEGER := 0;
    v_updated_partners INTEGER := 0;
    v_deleted_partners INTEGER := 0;
    i INTEGER;
BEGIN
    RAISE NOTICE '========================================';
    -- 权限校验：仅内部人员或车队长可以修改项目（2026-12-12 补充）
    IF NOT (public.is_internal_user()
          OR EXISTS (SELECT 1 FROM public.profiles pr WHERE pr.id = auth.uid() AND pr.role::text = 'fleet_manager')) THEN
        RAISE EXCEPTION '权限不足：仅内部人员或车队长可以修改项目';
    END IF;
    RAISE NOTICE '开始增量更新项目链路';
    RAISE NOTICE '项目ID: %', p_project_id;
    RAISE NOTICE '变更链路数: %', array_length(p_changed_chains, 1);
    RAISE NOTICE '删除链路数: %', array_length(p_deleted_chain_ids, 1);
    RAISE NOTICE '========================================';
    
    -- 第1步：更新项目基本信息
    UPDATE public.projects
    SET 
        name = p_project_data->>'name',
        start_date = (p_project_data->>'start_date')::DATE,
        end_date = (p_project_data->>'end_date')::DATE,
        manager = p_project_data->>'manager',
        loading_address = p_project_data->>'loading_address',
        unloading_address = p_project_data->>'unloading_address',
        finance_manager = p_project_data->>'finance_manager',
        planned_total_tons = (p_project_data->>'planned_total_tons')::NUMERIC,
        project_status = p_project_data->>'project_status',
        cargo_type = p_project_data->>'cargo_type',
        effective_quantity_type = COALESCE(
            (p_project_data->>'effective_quantity_type')::public.effective_quantity_type,
            'min_value'::public.effective_quantity_type
        ),
        updated_at = NOW()
    WHERE id = p_project_id;
    
    RAISE NOTICE '✓ 已更新项目基本信息';
    
    -- 第2步：删除被移除的链路
    IF p_deleted_chain_ids IS NOT NULL AND array_length(p_deleted_chain_ids, 1) > 0 THEN
        DELETE FROM public.project_partners
        WHERE chain_id = ANY(p_deleted_chain_ids);
        
        GET DIAGNOSTICS v_deleted_partners = ROW_COUNT;
        
        DELETE FROM public.partner_chains
        WHERE id = ANY(p_deleted_chain_ids);
        
        GET DIAGNOSTICS v_deleted_chains = ROW_COUNT;
        
        RAISE NOTICE '✓ 已删除 % 条链路，包含 % 个合作方配置', v_deleted_chains, v_deleted_partners;
    END IF;
    
    -- 第3步：处理变更的链路
    IF p_changed_chains IS NOT NULL THEN
        FOREACH v_chain IN ARRAY p_changed_chains
        LOOP
            v_chain_id := (v_chain->>'id')::UUID;
            
            IF v_chain_id IS NULL THEN
                -- 3.1 新增链路
                INSERT INTO public.partner_chains (
                    project_id,
                    chain_name,
                    description,
                    is_default,
                    billing_type_id,
                    user_id
                ) VALUES (
                    p_project_id,
                    v_chain->>'chain_name',
                    v_chain->>'description',
                    COALESCE((v_chain->>'is_default')::BOOLEAN, FALSE),
                    COALESCE((v_chain->>'billing_type_id')::BIGINT, 1),
                    auth.uid()
                ) RETURNING id INTO v_chain_id;
                
                RAISE NOTICE '✓ 新增链路: % (ID: %)', v_chain->>'chain_name', v_chain_id;
                v_updated_chains := v_updated_chains + 1;
            ELSE
                -- 3.2 更新现有链路
                UPDATE public.partner_chains
                SET 
                    chain_name = v_chain->>'chain_name',
                    description = COALESCE(v_chain->>'description', ''),
                    is_default = COALESCE((v_chain->>'is_default')::BOOLEAN, FALSE),
                    billing_type_id = COALESCE((v_chain->>'billing_type_id')::BIGINT, 1),
                    updated_at = NOW()
                WHERE id = v_chain_id
                  AND (
                    chain_name IS DISTINCT FROM (v_chain->>'chain_name') OR
                    description IS DISTINCT FROM COALESCE(v_chain->>'description', '') OR
                    is_default IS DISTINCT FROM COALESCE((v_chain->>'is_default')::BOOLEAN, FALSE) OR
                    billing_type_id IS DISTINCT FROM COALESCE((v_chain->>'billing_type_id')::BIGINT, 1)
                  );
                
                IF FOUND THEN
                    RAISE NOTICE '✓ 更新链路基本信息: % (ID: %)', v_chain->>'chain_name', v_chain_id;
                ELSE
                    RAISE NOTICE '- 链路基本信息未变化: % (ID: %)', v_chain->>'chain_name', v_chain_id;
                END IF;
                
                v_updated_chains := v_updated_chains + 1;
            END IF;
            
            -- 3.3 更新该链路的合作方配置
            -- 删除该链路的所有旧合作方配置（会触发 DELETE 触发器）
            DELETE FROM public.project_partners
            WHERE chain_id = v_chain_id;
            
            GET DIAGNOSTICS v_deleted_partners = ROW_COUNT;
            
            IF v_deleted_partners > 0 THEN
                RAISE NOTICE '  - 删除该链路的 % 个旧合作方配置', v_deleted_partners;
            END IF;
            
            -- ✅ 修复：插入新的合作方配置时添加 unit_price 字段
            FOR i IN 0..jsonb_array_length(v_chain->'partners')-1
            LOOP
                v_partner := v_chain->'partners'->i;
                
                INSERT INTO public.project_partners (
                    project_id,
                    chain_id,
                    partner_id,
                    level,
                    tax_rate,
                    calculation_method,
                    profit_rate,
                    unit_price,  -- ✅ 添加 unit_price 字段
                    user_id
                ) VALUES (
                    p_project_id,
                    v_chain_id,
                    (v_partner->>'partner_id')::UUID,
                    (v_partner->>'level')::INTEGER,
                    COALESCE((v_partner->>'tax_rate')::NUMERIC, 0),
                    COALESCE(v_partner->>'calculation_method', 'tax'),
                    COALESCE((v_partner->>'profit_rate')::NUMERIC, 0),
                    COALESCE((v_partner->>'unit_price')::NUMERIC, 0),  -- ✅ 添加 unit_price 值
                    auth.uid()
                );
                
                v_updated_partners := v_updated_partners + 1;
            END LOOP;
            
            RAISE NOTICE '  ✓ 插入 % 个新合作方配置', jsonb_array_length(v_chain->'partners');
        END LOOP;
    END IF;
    
    -- 第4步：返回结果
    RAISE NOTICE '========================================';
    RAISE NOTICE '增量更新完成：';
    RAISE NOTICE '  - 更新链路: % 条', v_updated_chains;
    RAISE NOTICE '  - 删除链路: % 条', v_deleted_chains;
    RAISE NOTICE '  - 更新合作方配置: % 个', v_updated_partners;
    RAISE NOTICE '========================================';
    
    RETURN jsonb_build_object(
        'success', true,
        'message', format('成功更新 %s 条链路，删除 %s 条链路，更新 %s 个合作方配置', 
                         v_updated_chains, v_deleted_chains, v_updated_partners),
        'updated_chains', v_updated_chains,
        'deleted_chains', v_deleted_chains,
        'updated_partners', v_updated_partners
    );
END;
$$;

COMMENT ON FUNCTION public.update_project_chains_incremental IS '增量更新项目链路配置（支持 unit_price 字段）- 修复定价法单价保存问题';
