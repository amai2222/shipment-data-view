-- ============================================================================
-- 20250117_00_backfill_ghost_objects.sql
--
-- 背景（04-database.md §2.3 幽灵对象）：
--   `payment_items` 与 `v_p_policy_count` 在多处迁移里被 INSERT / DELETE /
--   COMMENT ON TABLE / ALTER TABLE ... ENABLE ROW LEVEL SECURITY 引用，
--   但**从来没有任何迁移 CREATE 过它们** —— 它们只存在于生产库（手工建的）。
--   后果：从零重放迁移链时，20251028_create_single_payment_request.sql:120
--   就会 `relation "public.payment_items" does not exist` 直接失败。
--
-- 时间戳选择：
--   首个引用点是 20251028_create_single_payment_request.sql:120（INSERT），
--   其次是 20251107_add_comments_batch5_contracts_permissions.sql:225（COMMENT）。
--   两张基表 logistics_records / payment_requests 由
--   20250116_update_database_schema_comprehensive.sql:187/256 创建，
--   因此本文件排在 20250117 批次（时间戳 20250117，名字带 00_ 前缀排最前），
--   既晚于基表、又早于全部引用点。
--
-- 结构来源（非猜测，逐列有据）：
--   payment_items        ← src/integrations/supabase/types.ts:3401-3421（线上生成的
--                          Row 定义：created_at / logistics_record_id /
--                          payment_request_id / user_id）+ 外键名
--                          payment_items_payment_request_id_fkey、
--                          payment_items_logistics_record_id_fkey
--                          + 202612121206_fix_f9_merge_unmerge_payment_requests.sql:7
--                          注释「主键 (payment_request_id, logistics_record_id)」
--   v_p_policy_count     ← types.ts:4240-4246（count / updated_at）
--                          + 202612121500_rls_enable_sensitive_tables.sql:341 注释
--                          「之前排查留下的临时表（relkind=r）」
--   ⚠️ 注意：任务书描述 v_p_policy_count 为「视图」，但库中 relkind=r（表），
--      且迁移里用 `COMMENT ON TABLE` / `ALTER TABLE ... ENABLE ROW LEVEL SECURITY`
--      操作它 —— 视图不支持这两条语句。故此处按**表**建立，与库内实际一致。
--      （若人工核对后确认应为视图，需同步改 202612121500 的 ALTER TABLE 语句。）
--
-- ⚠️ 幂等：CREATE TABLE IF NOT EXISTS + 约束/索引的 DO 块探测，可重复执行。
-- ⚠️ 本文件字段由 types.ts 与引用点反推，字段精度/约束需人工确认。
-- ============================================================================

-- ============================================================================
-- 1. payment_items —— 付款申请单 ↔ 运单 明细关联表
-- ============================================================================
CREATE TABLE IF NOT EXISTS public.payment_items (
    payment_request_id uuid NOT NULL,
    logistics_record_id uuid NOT NULL,
    user_id uuid,
    created_at timestamptz DEFAULT now(),
    CONSTRAINT payment_items_pkey PRIMARY KEY (payment_request_id, logistics_record_id)
);

COMMENT ON TABLE public.payment_items IS
  '付款申请单明细：申请单与其覆盖的运单的多对多关联。主键 (payment_request_id, logistics_record_id)；2026-12-14 由 types.ts 反推补建（原为手工建表）';
COMMENT ON COLUMN public.payment_items.payment_request_id IS '付款申请单 ID → payment_requests.id';
COMMENT ON COLUMN public.payment_items.logistics_record_id IS '运单 ID → logistics_records.id';
COMMENT ON COLUMN public.payment_items.user_id IS '操作人（写入时记录，可空）';
COMMENT ON COLUMN public.payment_items.created_at IS '创建时间';

-- 外键（生产库已有；此处按 pg 命名规则补齐，已存在则跳过）
DO $fk$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'payment_items_payment_request_id_fkey'
          AND conrelid = 'public.payment_items'::regclass
    ) THEN
        ALTER TABLE public.payment_items
            ADD CONSTRAINT payment_items_payment_request_id_fkey
            FOREIGN KEY (payment_request_id) REFERENCES public.payment_requests(id)
            ON DELETE CASCADE;
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint
        WHERE conname = 'payment_items_logistics_record_id_fkey'
          AND conrelid = 'public.payment_items'::regclass
    ) THEN
        ALTER TABLE public.payment_items
            ADD CONSTRAINT payment_items_logistics_record_id_fkey
            FOREIGN KEY (logistics_record_id) REFERENCES public.logistics_records(id)
            ON DELETE CASCADE;
    END IF;
END;
$fk$;

-- 运单维度反查（取消合并 / 作废 / 删除运单时按 logistics_record_id 扫明细）
CREATE INDEX IF NOT EXISTS idx_payment_items_logistics_record_id
    ON public.payment_items (logistics_record_id);

ALTER TABLE public.payment_items ENABLE ROW LEVEL SECURITY;
GRANT SELECT, INSERT, UPDATE, DELETE ON public.payment_items TO authenticated;
GRANT ALL ON public.payment_items TO service_role;

-- ============================================================================
-- 2. v_p_policy_count —— RLS 策略数量统计表（注意：是表，不是视图，见文件头）
-- ============================================================================
CREATE TABLE IF NOT EXISTS public.v_p_policy_count (
    count integer,
    updated_at timestamptz DEFAULT now()
);

COMMENT ON TABLE public.v_p_policy_count IS
  'RLS 策略数量统计表（单行；relkind=r）。2026-12-14 由 types.ts 反推补建（原为手工建表）';
COMMENT ON COLUMN public.v_p_policy_count.count IS '策略数量统计';
COMMENT ON COLUMN public.v_p_policy_count.updated_at IS '更新时间';

ALTER TABLE public.v_p_policy_count ENABLE ROW LEVEL SECURITY;

-- 与 202612121500_rls_enable_sensitive_tables.sql:344 保持一致（只读）
DO $pol$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE schemaname = 'public'
          AND tablename = 'v_p_policy_count'
          AND policyname = 'v_p_policy_count_authenticated_select'
    ) THEN
        CREATE POLICY "v_p_policy_count_authenticated_select"
            ON public.v_p_policy_count
            FOR SELECT
            TO authenticated
            USING (true);
    END IF;
END;
$pol$;

GRANT SELECT ON public.v_p_policy_count TO authenticated;

-- ============================================================================
-- 3. 落地断言
-- ============================================================================
DO $assert$
BEGIN
    IF to_regclass('public.payment_items') IS NULL THEN
        RAISE EXCEPTION '20250117_00_backfill_ghost_objects: payment_items 未创建';
    END IF;
    IF to_regclass('public.v_p_policy_count') IS NULL THEN
        RAISE EXCEPTION '20250117_00_backfill_ghost_objects: v_p_policy_count 未创建';
    END IF;
END;
$assert$;
