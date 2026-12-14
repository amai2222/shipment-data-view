import { describe, expect, it } from 'vitest';
import {
  BILLING_TYPES,
  calcBilling,
  calcPayable,
  getBillingType,
  getEffectiveQuantity,
  round2,
} from '../billing';

/**
 * 这些断言直接对照 SQL 口径：
 * supabase/migrations/20261127_03_fix_chain_change_double.sql (L250-295)
 * 以及 src/pages/BusinessEntry/components/LogisticsFormDialog.tsx 的 effectiveQuantity。
 */
describe('billing_type_id 字典', () => {
  it('1=计重/吨, 2=计车/车, 3=计体积/立方, 4=计件/件', () => {
    expect(BILLING_TYPES[1]).toMatchObject({ name: '计重', unit: '吨' });
    expect(BILLING_TYPES[2]).toMatchObject({ name: '计车', unit: '车' });
    expect(BILLING_TYPES[3]).toMatchObject({ name: '计体积', unit: '立方' });
    expect(BILLING_TYPES[4]).toMatchObject({ name: '计件', unit: '件' });
  });

  it('缺省/非法值回落到计重', () => {
    expect(getBillingType(undefined).unit).toBe('吨');
    expect(getBillingType(99).unit).toBe('吨');
  });
});

describe('有效数量', () => {
  it('计车（billing_type_id=2）恒为 1，即使装了 30 吨', () => {
    expect(getEffectiveQuantity({ billingTypeId: 2, loadingWeight: 30, unloadingWeight: 29.8 })).toBe(1);
  });

  it('计重按项目口径取最小/装货/卸货', () => {
    expect(getEffectiveQuantity({ billingTypeId: 1, loadingWeight: 30, unloadingWeight: 29.5 })).toBe(29.5);
    expect(
      getEffectiveQuantity({ billingTypeId: 1, loadingWeight: 30, unloadingWeight: 29.5, quantityType: 'loading' }),
    ).toBe(30);
    expect(
      getEffectiveQuantity({ billingTypeId: 1, loadingWeight: 30, unloadingWeight: 29.5, quantityType: 'unloading' }),
    ).toBe(29.5);
  });

  it('只有一侧重量时直接用它，避免 0', () => {
    expect(getEffectiveQuantity({ billingTypeId: 1, loadingWeight: 12, unloadingWeight: 0 })).toBe(12);
  });
});

describe('税点法 tax', () => {
  it('base=1000, 税率 9% → 1000 / 0.91（不是 1000×1.09）', () => {
    const payable = calcPayable({ method: 'tax', base: 1000, taxRate: 0.09 });
    // 结果按 SQL ROUND(...,2) 落到 1098.90
    expect(payable).toBe(round2(1000 / 0.91));
    expect(payable).toBeCloseTo(1098.9, 2);
    expect(payable).not.toBeCloseTo(1090, 2);
  });

  it('税率缺失或为 1 时原样返回 base', () => {
    expect(calcPayable({ method: 'tax', base: 1000, taxRate: null })).toBe(1000);
    expect(calcPayable({ method: 'tax', base: 1000, taxRate: 1 })).toBe(1000);
  });
});

describe('利润法 profit', () => {
  it('base=1000, profit_rate=50, 有效数量=30 → 1050（不是 2500）', () => {
    // 关键回归点：profit 乘的是装货重量，不是有效数量；计车下有效数量恒为 1。
    const payable = calcPayable({
      method: 'profit',
      base: 1000,
      profitRate: 50,
      effectiveQuantity: 30,
      loadingWeight: 0,
    });
    expect(payable).toBe(1050);
    expect(payable).not.toBe(2500);
  });

  it('有装货重量时按 元/吨 累加（与 SQL 一致）', () => {
    expect(calcPayable({ method: 'profit', base: 1000, profitRate: 50, loadingWeight: 30 })).toBe(2500);
  });
});

describe('固定单价法 fixed_price', () => {
  it('有效数量 × 链路单价', () => {
    expect(calcPayable({ method: 'fixed_price', base: 9999, effectiveQuantity: 30, unitPrice: 20 })).toBe(600);
  });

  it('缺数量或缺单价时返回 0（不猜 base）', () => {
    expect(calcPayable({ method: 'fixed_price', base: 1000, effectiveQuantity: 0, unitPrice: 20 })).toBe(0);
    expect(calcPayable({ method: 'fixed_price', base: 1000, effectiveQuantity: 30, unitPrice: null })).toBe(0);
  });
});

describe('calcBilling 组合与精度', () => {
  it('计车 + 固定单价：无论多重，都按 1 × 单价', () => {
    const { effectiveQuantity, payable } = calcBilling({
      billingTypeId: 2,
      loadingWeight: 28,
      unloadingWeight: 27.6,
      method: 'fixed_price',
      base: 0,
      unitPrice: 800,
    });
    expect(effectiveQuantity).toBe(1);
    expect(payable).toBe(800);
  });

  it('round2 保留 2 位小数', () => {
    expect(round2(1098.9010989)).toBe(1098.9);
    expect(round2(0.005)).toBe(0.01);
  });
});
