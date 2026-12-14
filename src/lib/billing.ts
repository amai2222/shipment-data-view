/**
 * 计价纯函数（billing）
 * ============================================================================
 * 从数据库函数里「抽口径」到可单测的 TS，目的不是替代服务端计算，
 * 而是把易错的业务规则固化成可执行断言，防止回填/展示两端再次漂移。
 *
 * 口径来源（改动前请先读这两处，保持一致）：
 *   1. 有效数量（计车固定 1）：
 *      src/pages/BusinessEntry/components/LogisticsFormDialog.tsx
 *        —— effectiveQuantity useMemo（约 L140-170）
 *      同一逻辑在编辑回填分支重复一遍（约 L345-375），本次抽取即为消除该重复。
 *   2. 三种计价法：
 *      supabase/migrations/20261127_03_fix_chain_change_double.sql（约 L250-295）
 *        fixed_price : ROUND(有效数量 × unit_price, 2)
 *        profit      : ROUND(base + profit_rate × 装货重量, 2)（装货重量为空则 base + profit_rate）
 *        tax（默认） : ROUND(base / (1 - tax_rate), 2)
 *
 * 注意 profit 法的陷阱：它乘的是「装货重量」，不是「有效数量」。
 * 计车链路（billing_type_id=2）下有效数量恒为 1，若误用有效数量去乘利润，
 * 30 车的基础数据会算出 base + 50×30 = 2500，而正确结果是 base + 50 = 1050。
 * 单测已锁死这个差异。
 * ============================================================================
 */

/** billing_type_id 字典：与 logistics_records / 页面展示口径一致。 */
export const BILLING_TYPES = {
  1: { id: 1, name: '计重', unit: '吨' },
  2: { id: 2, name: '计车', unit: '车' },
  3: { id: 3, name: '计体积', unit: '立方' },
  4: { id: 4, name: '计件', unit: '件' },
} as const;

export type BillingTypeId = keyof typeof BILLING_TYPES;
export type CalculationMethod = 'tax' | 'profit' | 'fixed_price';

/** 计费类型默认值（链路未配置时按计重）。 */
export function getBillingType(id: number | null | undefined) {
  return BILLING_TYPES[(Number(id) || 1) as BillingTypeId] ?? BILLING_TYPES[1];
}

/** 有效数量的三种取值口径（项目配置 effective_quantity_type）。 */
export type QuantityType = 'min_value' | 'loading' | 'unloading';

export interface EffectiveQuantityInput {
  billingTypeId: number | null | undefined;
  loadingWeight?: number | null;
  unloadingWeight?: number | null;
  quantityType?: QuantityType | null;
}

/** 保留 2 位小数（与 SQL ROUND(..., 2) 对齐）。 */
export function round2(value: number): number {
  return Math.round((value + Number.EPSILON) * 100) / 100;
}

/**
 * 有效数量。
 * - 计车（billing_type_id === 2）：恒为 1，与装/卸重量无关；
 * - 计重/计方/计件：按项目配置取 装货 / 卸货 / 两者最小值。
 */
export function getEffectiveQuantity(input: EffectiveQuantityInput): number {
  const loading = Number(input.loadingWeight) || 0;
  const unloading = Number(input.unloadingWeight) || 0;

  if (Number(input.billingTypeId) === 2) return 1;

  switch (input.quantityType) {
    case 'loading':
      return loading;
    case 'unloading':
      return unloading;
    default: {
      if (loading > 0 && unloading > 0) return Math.min(loading, unloading);
      return loading || unloading || 0;
    }
  }
}

export interface PayableInput {
  method: CalculationMethod | string | null | undefined;
  /** 基础金额（运单 current_cost + extra_cost）。 */
  base: number;
  /** 有效数量（fixed_price 用）。 */
  effectiveQuantity?: number | null;
  /** 装货重量（profit 法用，见文件头说明）。 */
  loadingWeight?: number | null;
  /** 税点，小数形式：9% → 0.09。 */
  taxRate?: number | null;
  /** 利润：元/吨（有装货重量）或元/单。 */
  profitRate?: number | null;
  /** 链路单价（fixed_price 用）。 */
  unitPrice?: number | null;
}

/**
 * 按链路配置计算应付金额，返回保留 2 位小数的数字。
 * 与 SQL 实现逐条对齐；不合法输入返回 0（fixed_price 缺单价/数量的场景）。
 */
export function calcPayable(input: PayableInput): number {
  const base = Number(input.base) || 0;
  const method = (input.method || 'tax') as CalculationMethod;

  if (method === 'fixed_price') {
    const qty = Number(input.effectiveQuantity) || 0;
    const price = Number(input.unitPrice) || 0;
    if (qty <= 0 || price <= 0) return 0;
    return round2(qty * price);
  }

  if (method === 'profit') {
    const rate = Number(input.profitRate) || 0;
    const loadingWeight = Number(input.loadingWeight) || 0;
    return round2(loadingWeight > 0 ? base + rate * loadingWeight : base + rate);
  }

  // tax（默认）
  const taxRate = input.taxRate;
  if (taxRate !== null && taxRate !== undefined && Number(taxRate) !== 1) {
    return round2(base / (1 - Number(taxRate)));
  }
  return round2(base);
}

/** 一次性拿到「有效数量 + 应付金额」，便于回填脚本/页面复用。 */
export function calcBilling(input: EffectiveQuantityInput & Omit<PayableInput, 'effectiveQuantity'>) {
  const effectiveQuantity = getEffectiveQuantity(input);
  const payable = calcPayable({ ...input, effectiveQuantity });
  return { effectiveQuantity, payable };
}
