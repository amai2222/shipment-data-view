-- 202612121200_security_hardening_trigger.sql
-- 用途：修复货主余额 update 触发器符号相反的问题（S3）。
-- 来源：supabase/migrations/20261127_04_fix_balance_double_deduct.sql 第 1 段（前置检查）、
--       第 3 段（related_cost_id 列 + 索引）、第 5 段（AFTER UPDATE OF payable_amount 差额调整），
--       原文照抄；另加"停用旧 update 触发器"（迁移文件末尾的人工确认项）。
-- 不创建 trg_lpc_reverse_balance_on_delete：线上已有功能相同的 trigger_credit_balance_on_cost_delete，
--   再加会重复回补。
-- 不修改任何数据行；回滚见 ~/zkzy-backups/rollback-sec-20261212.sql。
BEGIN;
SET LOCAL lock_timeout = '5s';
SET LOCAL statement_timeout = '120s';

-- ===== 第 1 段【前置检查】：依赖对象与约束 =====
DO $$
BEGIN
    IF to_regclass('public.logistics_partner_costs') IS NULL THEN
        RAISE EXCEPTION '前置检查失败：表 public.logistics_partner_costs 不存在。';
    END IF;
    IF to_regclass('public.partner_balance') IS NULL THEN
        RAISE EXCEPTION '前置检查失败：表 public.partner_balance 不存在。';
    END IF;
    IF to_regclass('public.partner_balance_transactions') IS NULL THEN
        RAISE EXCEPTION '前置检查失败：表 public.partner_balance_transactions 不存在。';
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'partner_balance'
          AND column_name = 'partner_id'
    ) THEN
        RAISE EXCEPTION '前置检查失败：partner_balance 缺少 partner_id 字段。';
    END IF;

    -- 余额 upsert 依赖 partner_id 上的唯一约束/主键
    IF NOT EXISTS (
        SELECT 1
        FROM pg_index i
        JOIN pg_class rel     ON rel.oid = i.indrelid
        JOIN pg_namespace n   ON n.oid = rel.relnamespace
        JOIN pg_attribute a   ON a.attrelid = rel.oid AND a.attnum = i.indkey[0]
        WHERE n.nspname = 'public'
          AND rel.relname = 'partner_balance'
          AND i.indisunique = TRUE
          AND i.indnkeyatts = 1
          AND a.attname = 'partner_id'
          AND a.attnum > 0
    ) THEN
        RAISE EXCEPTION '前置检查失败：partner_balance.partner_id 上没有单列主键/唯一约束，ON CONFLICT (partner_id) 无法工作。';
    END IF;

    RAISE NOTICE '第 1 段通过：依赖对象与唯一约束齐备。';
END;
$$;

-- ===== 第 3 段：加列 + 索引 =====
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public'
          AND table_name   = 'partner_balance_transactions'
          AND column_name  = 'related_cost_id'
    ) THEN
        ALTER TABLE public.partner_balance_transactions ADD COLUMN related_cost_id UUID;
        RAISE NOTICE '第 3 段：已新增列 partner_balance_transactions.related_cost_id';
    ELSE
        RAISE NOTICE '第 3 段跳过：related_cost_id 已存在。';
    END IF;
END;
$$;

COMMENT ON COLUMN public.partner_balance_transactions.related_cost_id IS
  '关联的成本行ID（logistics_partner_costs.id）；用于回补/调整流水的幂等判断';

CREATE INDEX IF NOT EXISTS idx_pbt_related_cost_id
    ON public.partner_balance_transactions (related_cost_id);

-- 同一个成本行只允许一条 reverse 流水 → 从数据库层面保证回补幂等
CREATE UNIQUE INDEX IF NOT EXISTS uk_pbt_reverse_cost
    ON public.partner_balance_transactions (related_cost_id)
    WHERE transaction_type = 'reverse' AND related_cost_id IS NOT NULL;

-- ===== 第 5 段：AFTER UPDATE OF payable_amount 差额调整 =====
CREATE OR REPLACE FUNCTION public.trigger_adjust_balance_on_cost_update()
RETURNS TRIGGER
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
DECLARE
    v_partner_type  TEXT;
    v_diff          NUMERIC(15,2);  -- 新-旧；正数 = 应付变多 = 需要多扣
    v_balance_delta NUMERIC(15,2);  -- 余额增量；扣款为负
    v_before        NUMERIC(15,2);
    v_after         NUMERIC(15,2);
BEGIN
    SELECT p.partner_type::TEXT INTO v_partner_type
    FROM public.partners p
    WHERE p.id = NEW.partner_id;

    IF v_partner_type IS DISTINCT FROM '货主' THEN
        RETURN NEW;
    END IF;

    v_diff := ROUND(COALESCE(NEW.payable_amount, 0)::NUMERIC
                    - COALESCE(OLD.payable_amount, 0)::NUMERIC, 2);

    IF v_diff = 0 THEN
        RETURN NEW;
    END IF;

    v_balance_delta := -v_diff;  -- 应付 +10 → 余额 -10

    INSERT INTO public.partner_balance AS pb (partner_id, balance, updated_at)
    VALUES (NEW.partner_id, v_balance_delta, NOW())
    ON CONFLICT (partner_id) DO UPDATE
        SET balance    = pb.balance + v_balance_delta,
            updated_at = NOW()
    RETURNING pb.balance - v_balance_delta, pb.balance
    INTO v_before, v_after;

    INSERT INTO public.partner_balance_transactions (
        partner_id,
        transaction_type,
        transaction_category,
        amount,
        balance_before,
        balance_after,
        reference_type,
        reference_id,
        reference_number,
        description,
        created_by,
        related_cost_id
    ) VALUES (
        NEW.partner_id,
        'adjust',
        'waybill',
        v_balance_delta,
        v_before,
        v_after,
        'waybill',
        NEW.logistics_record_id,
        NULL,
        format('成本行金额调整：运单ID %s，成本行ID %s，原 ¥%s → 新 ¥%s（余额变动 ¥%s）',
               NEW.logistics_record_id, NEW.id,
               COALESCE(OLD.payable_amount, 0), COALESCE(NEW.payable_amount, 0), v_balance_delta),
        auth.uid(),
        NEW.id
    );

    RETURN NEW;
END;
$$;

COMMENT ON FUNCTION public.trigger_adjust_balance_on_cost_update() IS
  '成本行 payable_amount 变更时按差额调整货主余额，并写 type=adjust 流水';

DROP TRIGGER IF EXISTS trg_lpc_adjust_balance_on_update ON public.logistics_partner_costs;
CREATE TRIGGER trg_lpc_adjust_balance_on_update
AFTER UPDATE OF payable_amount ON public.logistics_partner_costs
FOR EACH ROW
WHEN (OLD.payable_amount IS DISTINCT FROM NEW.payable_amount)
EXECUTE FUNCTION public.trigger_adjust_balance_on_cost_update();

-- ===== 停用旧 update 触发器（符号相反：把 新-旧 直接加到余额上）。
-- 只 DISABLE 不 DROP，回滚只需 ENABLE TRIGGER。 =====
ALTER TABLE public.logistics_partner_costs
    DISABLE TRIGGER trigger_recalculate_balance_on_cost_update;

COMMIT;

-- ===== 只读校验 =====
SELECT tgname, tgenabled FROM pg_trigger
WHERE tgrelid = 'public.logistics_partner_costs'::regclass AND NOT tgisinternal ORDER BY tgname;
