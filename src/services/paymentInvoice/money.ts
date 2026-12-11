/**
 * 支付 / 发票模块 — 金额计算（纯函数，无副作用）
 *
 * 金额一律按"分"做整数运算，避免 0.1 + 0.2 = 0.30000000000000004 这类浮点漂移。
 * 数据库端的运费 / 应收重算在 SQL 函数里，这里只负责前端录入与展示。
 */

/** 金额保留的小数位 */
export const AMOUNT_DECIMALS = 2;

export type AmountInput = string | number | null | undefined;

/**
 * 解析录入框里的金额。
 * 规则与原页面一致：空串、'-'、非数字返回 null（表示"未录入 / 非法"）。
 */
export function parseAmountInput(value: AmountInput): number | null {
  if (value === null || value === undefined) return null;
  if (typeof value === 'number') return Number.isFinite(value) ? value : null;
  const s = value.trim();
  if (s === '' || s === '-') return null;
  const n = parseFloat(s);
  return Number.isFinite(n) ? n : null;
}

/** 金额是否合法（数字且不为负） */
export function isValidAmount(value: AmountInput): boolean {
  const n = parseAmountInput(value);
  return n !== null && n >= 0;
}

/**
 * 四舍五入到 2 位小数，返回数值。
 * 用 toFixed 实现，与页面原有写法 parseFloat(x.toFixed(2)) 结果逐位一致。
 */
export function roundAmount(value: AmountInput): number {
  const n = parseAmountInput(value);
  if (n === null) return 0;
  return Number(n.toFixed(AMOUNT_DECIMALS));
}

/** 四舍五入到 2 位小数，返回固定两位小数的字符串（用于写回录入框 / 提交） */
export function formatAmount(value: AmountInput): string {
  return roundAmount(value).toFixed(AMOUNT_DECIMALS);
}

/**
 * 按分整数求和，结果无浮点漂移。
 * 每项先按 roundAmount 的规则取整到分（两处取整口径一致），再相加。
 * 非法值按 0 计（与原页面 `parseFloat(...) || 0` 一致）。
 */
export function sumAmounts(values: readonly AmountInput[]): number {
  let cents = 0;
  for (const v of values) {
    const n = parseAmountInput(v);
    if (n === null) continue;
    cents += Math.round(roundAmount(n) * 10 ** AMOUNT_DECIMALS);
  }
  return cents / 10 ** AMOUNT_DECIMALS;
}
