-- =============================================================================
-- 货主余额重基线（BALREC）：把每个合作方的 partner_balance 重置为"应有余额"
--
--   应有余额 = 资金类流水净额(收款/充值/退款/服务费/逾期费)  -  计入余额系统的货主成本行应付合计
--
--   口径开关 include_pre_launch：
--     true  = 全量口径：计入 partner_type='货主' 的全部现存成本行（含 2025-11-14 余额功能上线前创建、从未被扣款的行）
--     false = 系统口径：只计入"已进入余额系统"的成本行
--             = 有过扣款流水的 (运单,货主) 的现存行 + 上线后创建但漏扣的行；上线前创建且从未扣款的行不追溯
--   include_non_shipper：
--     false = 非"货主"类型但余额非 0 的合作方（冠县昇仓仓储，现为合作商）不动，只在清单里列出
--     true  = 一并重置（非货主不计成本行 → 应有余额 = 资金类流水 = 0）
--
-- 保护：
--   1) 防重复：已存在同 reference_number 的审计流水则中止；事务开始即对 partner_balance /
--      partner_balance_transactions 加 SHARE ROW EXCLUSIVE 锁，并发执行会串行化
--   2) 前置断言：余额==流水累计（逐合作方）、流水可按(运单,合作方)完整归集、触发器开关状态正确，
--      任一不满足直接 RAISE EXCEPTION 回滚
--   3) 审计流水：每个合作方 1 条，reference_type='balance_correction'，reference_number=:tag，
--      amount = 修正额，balance_before/after 逐行可核
--   4) 修正后断言：余额 == 应有余额 且 余额 == 流水累计，否则回滚
--   5) 不建备份表：修正前快照由本脚本输出（balance_before 列），回滚只需审计流水
--
-- 试运行（默认，最后 ROLLBACK）：
--   psql -X -v ON_ERROR_STOP=1 -v include_pre_launch=true -v include_non_shipper=false -v do_commit=0 -f 02_fix_partner_balance.sql
-- 正式执行：把 do_commit=0 改成 do_commit=1（唯一区别是结尾 COMMIT）
-- 回滚：见 03_rollback_balrec.sql
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on
\pset pager off
\pset format aligned

\if :{?include_pre_launch}
\else
  \set include_pre_launch true
\endif
\if :{?include_non_shipper}
\else
  \set include_non_shipper false
\endif
\if :{?do_commit}
\else
  \set do_commit 0
\endif
\if :{?tag}
\else
  \set tag BALREC-20261212
\endif

BEGIN;

SELECT set_config('balrec.tag', :'tag', true)
     , set_config('balrec.include_pre_launch', :'include_pre_launch', true)
     , set_config('balrec.include_non_shipper', :'include_non_shipper', true)
     , set_config('balrec.launch_ts', '2025-11-14 03:44:05.748066+00', true);

-- ---------------------------------------------------------------------------
-- 1. 防重复
-- ---------------------------------------------------------------------------
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM public.partner_balance_transactions
             WHERE reference_number = current_setting('balrec.tag')) THEN
    RAISE EXCEPTION '中止：已存在 reference_number=% 的审计流水，禁止重复执行', current_setting('balrec.tag');
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 2. 加锁：阻止并发的成本行/余额触发器在本事务期间改余额
-- ---------------------------------------------------------------------------
LOCK TABLE public.partner_balance, public.partner_balance_transactions IN SHARE ROW EXCLUSIVE MODE;
LOCK TABLE public.logistics_partner_costs IN SHARE MODE;

-- ---------------------------------------------------------------------------
-- 3. 前置断言
-- ---------------------------------------------------------------------------
DO $do$
DECLARE
  v_bad text;
  v_n   int;
BEGIN
  -- 3.0 触发器状态：insert/update/delete 三个必须启用，方向记反的旧触发器必须停用
  SELECT count(*) INTO v_n FROM pg_trigger
  WHERE tgrelid = 'public.logistics_partner_costs'::regclass AND tgenabled IN ('O','A')
    AND tgname IN ('trigger_deduct_balance_on_cost_insert', 'trg_lpc_adjust_balance_on_update',
                   'trigger_credit_balance_on_cost_delete', 'trigger_recalculate_balance_on_cost_update');
  IF v_n <> 3
     OR (SELECT tgenabled NOT IN ('O','A') FROM pg_trigger
         WHERE tgrelid = 'public.logistics_partner_costs'::regclass AND tgname = 'trigger_recalculate_balance_on_cost_update') IS NOT TRUE THEN
    RAISE EXCEPTION '中止：余额触发器开关状态不符合要求（insert/update/delete 三个必须启用、旧触发器 trigger_recalculate_balance_on_cost_update 必须停用），先修触发器再修数据';
  END IF;

  -- 3.1 余额 == 流水累计（逐合作方），否则说明余额被人手改过或流水被删过，不能按本脚本修
  SELECT string_agg(p.name || ' 差 ' || (b.balance - COALESCE(t.s,0)), '; ')
    INTO v_bad
  FROM public.partner_balance b JOIN public.partners p ON p.id = b.partner_id
  LEFT JOIN (SELECT partner_id, sum(amount) s FROM public.partner_balance_transactions GROUP BY 1) t ON t.partner_id = b.partner_id
  WHERE abs(b.balance - COALESCE(t.s,0)) > 0.01;
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '中止：以下合作方 余额<>流水累计，需先人工核对：%', v_bad;
  END IF;

  -- 3.2 有成本行却没有余额行的货主（会被漏修）
  SELECT string_agg(p.name, ', ') INTO v_bad
  FROM (SELECT DISTINCT c.partner_id FROM public.logistics_partner_costs c
        JOIN public.partners p ON p.id = c.partner_id AND p.partner_type = '货主') z
  JOIN public.partners p ON p.id = z.partner_id
  LEFT JOIN public.partner_balance b ON b.partner_id = z.partner_id
  WHERE b.partner_id IS NULL;
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '中止：以下货主有成本行但 partner_balance 无记录，请先确认：%', v_bad;
  END IF;
END $do$;

-- ---------------------------------------------------------------------------
-- 4. (运单, 合作方) 明细
--    tx_eff = 流水原值 - 2*旧调整原值  ==  BALFIX 之后该 (运单,合作方) 的流水净额
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE balrec_pair ON COMMIT DROP AS
WITH tx AS (
  SELECT reference_id AS rid, partner_id,
         sum(amount)                                             AS tx_raw,
         count(*) FILTER (WHERE description LIKE '运单应付：%')  AS n_deduct,
         sum(amount) FILTER (WHERE description LIKE '运单应付调整：%') AS adj_old
  FROM public.partner_balance_transactions
  WHERE transaction_category = 'waybill' AND reference_id IS NOT NULL
  GROUP BY 1, 2),
cost AS (
  SELECT logistics_record_id AS rid, partner_id,
         sum(payable_amount)                                                  AS cost_amt,
         count(*)                                                             AS n_cost,
         sum(payable_amount) FILTER (WHERE created_at <  current_setting('balrec.launch_ts')::timestamptz) AS cost_pre,
         sum(payable_amount) FILTER (WHERE created_at >= current_setting('balrec.launch_ts')::timestamptz) AS cost_post
  FROM public.logistics_partner_costs
  GROUP BY 1, 2)
SELECT COALESCE(t.partner_id, c.partner_id) AS partner_id,
       COALESCE(t.rid, c.rid)               AS rid,
       COALESCE(t.tx_raw, 0) - 2 * COALESCE(t.adj_old, 0) AS tx_eff,
       t.n_deduct,
       COALESCE(c.cost_amt, 0)  AS cost_amt,
       COALESCE(c.cost_pre, 0)  AS cost_pre,
       COALESCE(c.cost_post, 0) AS cost_post,
       COALESCE(c.n_cost, 0)    AS n_cost
FROM tx t FULL JOIN cost c USING (rid, partner_id);

-- 3.3 流水必须能按 (运单,合作方) 完整归集（否则差额无法归因，不能修）
DO $$
DECLARE v_bad text;
BEGIN
  -- 运单类流水(含已做的 BALFIX 修正) = Σ(tx_eff)；tx_eff 已含 BALFIX 的 -2*旧调整，所以两边都取"修正后"的口径
  SELECT string_agg(f.name || ' 流水 ' || l.s || ' vs 归集 ' || COALESCE(a.s,0), '; ') INTO v_bad
  FROM (SELECT partner_id, sum(amount) s FROM public.partner_balance_transactions
        WHERE transaction_category IN ('waybill','adjustment') GROUP BY 1) l
  JOIN public.partners f ON f.id = l.partner_id
  LEFT JOIN (SELECT partner_id, sum(tx_eff) s FROM balrec_pair GROUP BY 1) a ON a.partner_id = l.partner_id
  WHERE abs(l.s - COALESCE(a.s,0)) > 0.01;
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '中止：运单类流水无法按(运单,合作方)完整归集（存在未预期的流水形态）：%', v_bad;
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 5. 修正计划
-- ---------------------------------------------------------------------------
CREATE TEMP TABLE balrec_plan ON COMMIT DROP AS
WITH agg AS (
  SELECT partner_id,
         sum(cost_amt)                                        AS cost_all,
         sum(cost_pre)                                        AS cost_pre,
         sum(cost_amt)  FILTER (WHERE n_deduct > 0)           AS cost_deduct_pairs,
         sum(cost_post) FILTER (WHERE n_deduct IS NULL)      AS cost_post_no_deduct,
         sum(n_cost)    FILTER (WHERE n_deduct > 0)          AS n_cost_deduct_pairs,
         sum(n_cost)    FILTER (WHERE n_deduct IS NULL)      AS n_cost_no_deduct
  FROM balrec_pair GROUP BY 1),
money AS (
  SELECT partner_id, sum(amount) AS money
  FROM public.partner_balance_transactions
  WHERE transaction_category NOT IN ('waybill', 'adjustment')
  GROUP BY 1),
base AS (
SELECT b.partner_id, p.name, p.partner_type,
       b.balance                                               AS balance_before,
       COALESCE(m.money, 0)                                    AS money,
       CASE WHEN p.partner_type = '货主' AND current_setting('balrec.include_pre_launch')::boolean
                 THEN COALESCE(a.cost_all, 0)
            WHEN p.partner_type = '货主' THEN COALESCE(a.cost_deduct_pairs, 0) + COALESCE(a.cost_post_no_deduct, 0)
            ELSE 0 END                                          AS cost_counted,
       CASE WHEN p.partner_type = '货主' AND current_setting('balrec.include_pre_launch')::boolean
                 THEN COALESCE(a.n_cost_deduct_pairs,0) + COALESCE(a.n_cost_no_deduct,0)
            WHEN p.partner_type = '货主' THEN COALESCE(a.n_cost_deduct_pairs, 0)
            ELSE 0 END                                          AS n_cost_counted,
       COALESCE(a.cost_pre, 0)                                 AS cost_pre_launch,
       CASE WHEN current_setting('balrec.include_non_shipper')::boolean OR p.partner_type = '货主'
            THEN true ELSE false END                            AS apply
FROM public.partner_balance b
JOIN public.partners p ON p.id = b.partner_id
LEFT JOIN agg a ON a.partner_id = b.partner_id
LEFT JOIN money m ON m.partner_id = b.partner_id)
SELECT base.*,
       round(money - cost_counted, 2)                              AS target,
       round(money - cost_counted - balance_before, 2)             AS correction,
       round(balance_before + (money - cost_counted - balance_before), 2) AS balance_after
FROM base;

\echo
\echo '================ 修正前快照 + 修正计划（口径见第一行） ================'
SELECT CASE WHEN current_setting('balrec.include_pre_launch')::boolean
            THEN '口径A：计入货主全部现存成本行' ELSE '口径B：只计入已进入余额系统的成本行' END AS caliber;
SELECT name AS "合作方", partner_type AS "类型",
       apply AS "是否修正",
       balance_before  AS "修正前余额",
       money           AS "资金类流水",
       n_cost_counted  AS "计入成本行数",
       cost_counted    AS "计入成本行应付",
       cost_pre_launch AS "其中:上线前未扣款行",
       target          AS "应有余额",
       correction      AS "修正额",
       balance_after   AS "修正后余额"
FROM balrec_plan
WHERE apply OR balance_before <> 0 OR cost_counted <> 0 OR cost_pre_launch <> 0
ORDER BY apply DESC, correction;

-- ---------------------------------------------------------------------------
-- 6. 修正余额 + 写审计流水
-- ---------------------------------------------------------------------------
UPDATE public.partner_balance b
SET balance = f.balance_after, updated_at = now()
FROM balrec_plan f
WHERE b.partner_id = f.partner_id AND f.apply AND f.correction <> 0;

INSERT INTO public.partner_balance_transactions
  (partner_id, transaction_type, transaction_category, amount, balance_before, balance_after,
   reference_type, reference_number, description, created_at)
SELECT partner_id,
       CASE WHEN correction > 0 THEN 'recharge' ELSE 'deduct' END,
       'adjustment',
       correction, balance_before, balance_after,
       'balance_correction', current_setting('balrec.tag'),
       format('%s 余额重基线：口径=%s；计入成本行 %s 行/应付 ¥%s（其中上线前创建未扣款 ¥%s）；资金类流水 ¥%s；修正前 ¥%s → 修正后 ¥%s',
              current_setting('balrec.tag'),
              CASE WHEN current_setting('balrec.include_pre_launch')::boolean THEN '全量现存货主成本行' ELSE '仅余额系统内成本行' END,
              n_cost_counted, cost_counted, cost_pre_launch, money, balance_before, balance_after),
       now()
FROM balrec_plan
WHERE apply AND correction <> 0;

-- ---------------------------------------------------------------------------
-- 7. 修正后断言：余额 == 应有余额 == 流水累计；且修正后不再有被修正的合作方与成本对不上
-- ---------------------------------------------------------------------------
DO $$
DECLARE v_bad text;
BEGIN
  SELECT string_agg(f.name || ' 余额 ' || b.balance || ' 应为 ' || f.target, '; ') INTO v_bad
  FROM balrec_plan f JOIN public.partner_balance b ON b.partner_id = f.partner_id
  WHERE f.apply AND abs(b.balance - f.target) > 0.01;
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '修正后校验失败(余额<>应有余额)，回滚：%', v_bad;
  END IF;

  SELECT string_agg(p.name || ' 余额 ' || b.balance || ' 流水 ' || COALESCE(t.s,0), '; ') INTO v_bad
  FROM public.partner_balance b JOIN public.partners p ON p.id = b.partner_id
  LEFT JOIN (SELECT partner_id, sum(amount) s FROM public.partner_balance_transactions GROUP BY 1) t ON t.partner_id = b.partner_id
  WHERE abs(b.balance - COALESCE(t.s,0)) > 0.01;
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '修正后校验失败(余额<>流水累计)，回滚：%', v_bad;
  END IF;

  SELECT string_agg(f.name || ' 审计流水 ' || n || ' 条', '; ') INTO v_bad
  FROM balrec_plan f
  LEFT JOIN (SELECT partner_id, count(*) n FROM public.partner_balance_transactions
             WHERE reference_number = current_setting('balrec.tag') GROUP BY 1) t ON t.partner_id = f.partner_id
  WHERE f.apply AND f.correction <> 0 AND COALESCE(t.n,0) <> 1;
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '审计流水条数不对，回滚：%', v_bad;
  END IF;
END $$;

\echo
\echo '================ 修正后核对：余额 vs 资金类流水 - 现存货主成本行应付 ================'
SELECT p.name AS "合作方", b.balance AS "余额(事务内)",
       COALESCE(m.s,0) AS "资金类流水",
       CASE WHEN p.partner_type = '货主' THEN COALESCE(c.s,0) ELSE 0 END AS "现存货主成本行应付",
       b.balance - COALESCE(m.s,0) + CASE WHEN p.partner_type = '货主' THEN COALESCE(c.s,0) ELSE 0 END AS "差额",
       CASE WHEN p.partner_type <> '货主' THEN '非货主' ELSE 'OK' END AS "备注"
FROM public.partner_balance b
JOIN public.partners p ON p.id = b.partner_id
LEFT JOIN (SELECT partner_id, sum(amount) s FROM public.partner_balance_transactions
           WHERE transaction_category NOT IN ('waybill','adjustment') GROUP BY 1) m ON m.partner_id = b.partner_id
LEFT JOIN (SELECT partner_id, sum(payable_amount) s FROM public.logistics_partner_costs GROUP BY 1) c ON c.partner_id = b.partner_id
WHERE b.balance <> 0 OR COALESCE(c.s,0) <> 0 OR p.partner_type = '货主'
ORDER BY p.partner_type, p.name;

\echo
\if :do_commit
  \echo '>>> do_commit=1：正式提交'
  COMMIT;
\else
  \echo '>>> do_commit=0：试运行，回滚（数据未改动）'
  ROLLBACK;
\endif
