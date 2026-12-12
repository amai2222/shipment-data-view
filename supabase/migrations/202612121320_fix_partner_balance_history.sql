-- 2026-12-12 修正货主历史余额：旧触发器 trigger_recalculate_balance_on_cost_update
-- 在运单成本变动时把余额变动方向记反了（应为"成本增加则余额减少"，实际记成了同向）。
-- 每条"运单应付调整"流水 amount == D（新金额-原金额），正确影响应为 -D，故每个货主的修正额 = -2 * sum(amount)。
BEGIN;
-- 防重复执行：已写入过修正流水则直接中止（本脚本没有重复执行保护的话会把余额再加一次）
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM partner_balance_transactions WHERE reference_number = 'BALFIX-20261212') THEN
    RAISE EXCEPTION '中止：余额修正已执行过（已存在 BALFIX-20261212 的审计流水），禁止重复执行';
  END IF;
END $$;
-- 回滚脚本见 ubantu ~/zkzy-backups/03_rollback_balance_fix.sql（逐货主减回修正额并删除这 6 条审计流水）
CREATE TEMP TABLE bal_fix AS
SELECT p.id AS partner_id, p.name, b.balance AS balance_before,
       -2 * sum(t.amount) AS correction, count(*) AS n_rows
FROM partner_balance_transactions t
JOIN partners p ON p.id = t.partner_id
JOIN partner_balance b ON b.partner_id = p.id
WHERE t.description LIKE '%运单应付调整%'
GROUP BY p.id, p.name, b.balance;

UPDATE partner_balance b
SET balance = balance + f.correction, updated_at = now()
FROM bal_fix f
WHERE b.partner_id = f.partner_id;

INSERT INTO partner_balance_transactions
(id, partner_id, transaction_type, transaction_category, amount, balance_before, balance_after,
 reference_type, reference_number, description, created_at)
SELECT gen_random_uuid(), f.partner_id,
       CASE WHEN f.correction > 0 THEN 'recharge' ELSE 'deduct' END,
       'adjustment', f.correction, f.balance_before, f.balance_before + f.correction,
       'balance_correction', 'BALFIX-20261212',
       '2026-12-12 修正历史运单应付调整记反方向的错误：涉及 ' || f.n_rows || ' 条"运单应付调整"流水，修正额 ¥' || f.correction || '（修正前余额 ¥' || f.balance_before || '）',
       now()
FROM bal_fix f;

SELECT name, balance_before, correction, balance_before + correction AS balance_after, n_rows FROM bal_fix ORDER BY correction;
COMMIT;
