-- =============================================================================
-- 回滚 02_fix_partner_balance.sql（BALREC）
--   依据审计流水逐合作方把余额减回修正额，并删除这些审计流水。不依赖备份表。
--   保护：tag 不存在 / 同一合作方审计流水不是恰好 1 条 / 回滚后 余额<>流水累计 → 全部回滚。
--   试运行：psql -X -v ON_ERROR_STOP=1 -v do_commit=0 -f 03_rollback_balrec.sql
-- =============================================================================
\set ON_ERROR_STOP on
\set QUIET on
\pset pager off
\if :{?do_commit}
\else
  \set do_commit 0
\endif
\if :{?tag}
\else
  \set tag BALREC-20261212
\endif

BEGIN;
SELECT set_config('balrec.tag', :'tag', true);

DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM public.partner_balance_transactions WHERE reference_number = current_setting('balrec.tag')) THEN
    RAISE EXCEPTION '中止：没有 reference_number=% 的审计流水，无需回滚', current_setting('balrec.tag');
  END IF;
END $$;

LOCK TABLE public.partner_balance, public.partner_balance_transactions IN SHARE ROW EXCLUSIVE MODE;

DO $$
DECLARE v_bad text;
BEGIN
  SELECT string_agg(p.name || ' ' || n || ' 条', ', ') INTO v_bad
  FROM (SELECT partner_id, count(*) n FROM public.partner_balance_transactions
        WHERE reference_number = current_setting('balrec.tag') GROUP BY 1) z
  JOIN public.partners p ON p.id = z.partner_id
  WHERE z.n <> 1;
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '中止：以下合作方的审计流水不是恰好 1 条，不能自动回滚：%', v_bad;
  END IF;
END $$;

CREATE TEMP TABLE balrec_rb ON COMMIT DROP AS
SELECT t.partner_id, p.name, b.balance AS balance_before, t.amount AS correction,
       t.balance_after AS balance_at_fix
FROM public.partner_balance_transactions t
JOIN public.partners p ON p.id = t.partner_id
JOIN public.partner_balance b ON b.partner_id = t.partner_id
WHERE t.reference_number = current_setting('balrec.tag');

SELECT name AS "合作方", balance_before AS "回滚前余额", -correction AS "回滚调整额",
       balance_before - correction AS "回滚后余额", balance_at_fix AS "修正时的余额(应相同)"
FROM balrec_rb ORDER BY name;

-- 修正之后若余额又被业务改动过，则不允许自动回滚（会把后续业务流水一起抹掉）
DO $$
DECLARE v_bad text;
BEGIN
  SELECT string_agg(name || ' 当前 ' || balance_before || '，修正时 ' || balance_at_fix, '; ') INTO v_bad
  FROM balrec_rb WHERE abs(balance_before - balance_at_fix) > 0.01;
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '中止：修正后余额已有后续变动，不能整笔回滚，请人工处理：%', v_bad;
  END IF;
END $$;

UPDATE public.partner_balance b
SET balance = b.balance - r.correction, updated_at = now()
FROM balrec_rb r WHERE b.partner_id = r.partner_id;

DELETE FROM public.partner_balance_transactions WHERE reference_number = current_setting('balrec.tag');

DO $$
DECLARE v_bad text;
BEGIN
  SELECT string_agg(p.name || ' 余额 ' || b.balance || ' 流水 ' || COALESCE(t.s,0), '; ') INTO v_bad
  FROM public.partner_balance b JOIN public.partners p ON p.id = b.partner_id
  LEFT JOIN (SELECT partner_id, sum(amount) s FROM public.partner_balance_transactions GROUP BY 1) t ON t.partner_id = b.partner_id
  WHERE abs(b.balance - COALESCE(t.s,0)) > 0.01;
  IF v_bad IS NOT NULL THEN
    RAISE EXCEPTION '回滚后校验失败(余额<>流水累计)，回滚：%', v_bad;
  END IF;
END $$;

\echo
\if :do_commit
  \echo '>>> do_commit=1：正式提交'
  COMMIT;
\else
  \echo '>>> do_commit=0：试运行，回滚（数据未改动）'
  ROLLBACK;
\endif
