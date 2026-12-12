/**
 * 支付 / 发票模块 — 金额计算（纯函数，无副作用）
 *
 * 金额一律按"分"做整数运算，避免 0.1 + 0.2 = 0.30000000000000004 这类浮点漂移。
 * 数据库端的运费 / 应收重算在 SQL 函数里，这里只负责前端录入与展示。
 */

/** 金额保留的小数位 */
export const AMOUNT_DECIMALS = 2;

export type AmountInput = string | number | null | undefined;

/** 合法金额文本：可选负号 + 整数位 + 至多一个小数部分（不接受 12abc、1e3、千分位等写法） */
const AMOUNT_TEXT_PATTERN = /^-?\d+(\.\d+)?$/;

/**
 * 解析金额为"分"（整数）。
 * 按字符串的十进制位逐位取整（第三位小数起四舍五入），不经过二进制浮点，
 * 所以 '1.005' → 101、'2.675' → 268，不会像 Number(n.toFixed(2)) 那样少进一位。
 * 空串、'-'、非数字返回 null（表示"未录入 / 非法"）。
 */
export function parseAmountToCents(value: AmountInput): number | null {
  if (value === null || value === undefined) return null;
  let text: string;
  if (typeof value === 'number') {
    if (!Number.isFinite(value)) return null;
    text = String(value);
    if (!AMOUNT_TEXT_PATTERN.test(text)) return Math.round(value * 10 ** AMOUNT_DECIMALS);
  } else {
    text = value.trim();
    if (text === '' || text === '-') return null;
  }
  if (!AMOUNT_TEXT_PATTERN.test(text)) return null;

  const negative = text.startsWith('-');
  const [intPart, fracPart = ''] = (negative ? text.slice(1) : text).split('.');
  // 保留两位小数，第三位小数 ≥ 5 进一位
  const keep = fracPart.padEnd(AMOUNT_DECIMALS, '0').slice(0, AMOUNT_DECIMALS);
  const roundUp = fracPart.length > AMOUNT_DECIMALS && fracPart[AMOUNT_DECIMALS] >= '5';
  const cents = Number(intPart + keep) + (roundUp ? 1 : 0);
  return negative ? -cents : cents;
}

/** 解析录入框里的金额（元）。非法返回 null。 */
export function parseAmountInput(value: AmountInput): number | null {
  const cents = parseAmountToCents(value);
  return cents === null ? null : cents / 10 ** AMOUNT_DECIMALS;
}

/** 金额是否合法（数字且不为负） */
export function isValidAmount(value: AmountInput): boolean {
  const cents = parseAmountToCents(value);
  return cents !== null && cents >= 0;
}

/**
 * 四舍五入到 2 位小数，返回数值。
 * 按十进制字符串四舍五入（见 parseAmountToCents），非法输入得到 0。
 */
export function roundAmount(value: AmountInput): number {
  return parseAmountInput(value) ?? 0;
}

/**
 * 未收款金额（分）= 开票金额 - 已收款金额；非法值按 0 计。
 * 全程整数运算，用于"收款金额是否超过未收款金额"的比较。
 */
export function remainingAmountCents(invoiceAmount: AmountInput, totalReceived: AmountInput): number {
  const invoice = parseAmountToCents(invoiceAmount) ?? 0;
  const received = parseAmountToCents(totalReceived) ?? 0;
  return invoice - received;
}

/** 四舍五入到 2 位小数，返回固定两位小数的字符串（用于写回录入框 / 提交） */
export function formatAmount(value: AmountInput): string {
  return roundAmount(value).toFixed(AMOUNT_DECIMALS);
}

/**
 * 按分整数求和，结果无浮点漂移。
 * 每项先按 parseAmountToCents 的规则取整到分（两处取整口径一致），再相加。
 * 非法值按 0 计（与原页面 `parseFloat(...) || 0` 一致）。
 */
export function sumAmounts(values: readonly AmountInput[]): number {
  let cents = 0;
  for (const v of values) {
    cents += parseAmountToCents(v) ?? 0;
  }
  return cents / 10 ** AMOUNT_DECIMALS;
}
