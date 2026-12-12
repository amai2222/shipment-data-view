import { describe, it, expect } from 'vitest';
import {
  parseAmountToCents,
  parseAmountInput,
  isValidAmount,
  roundAmount,
  formatAmount,
  sumAmounts,
  remainingAmountCents,
} from './money';

describe('parseAmountToCents', () => {
  it('数字字符串按十进制位解析为分', () => {
    expect(parseAmountToCents('12.5')).toBe(1250);
    expect(parseAmountToCents(' 100 ')).toBe(10000);
    expect(parseAmountToCents('0')).toBe(0);
    expect(parseAmountToCents('0.07')).toBe(7);
    expect(parseAmountToCents('88.88')).toBe(8888);
  });

  it('第三位小数四舍五入：1.005 / 2.675 不再少进一位', () => {
    expect(parseAmountToCents('1.005')).toBe(101);
    expect(parseAmountToCents('2.675')).toBe(268);
    expect(parseAmountToCents('1.004')).toBe(100);
    expect(parseAmountToCents('3.14159')).toBe(314);
  });

  it('负数按绝对值取整后保留符号', () => {
    expect(parseAmountToCents('-1.005')).toBe(-101);
    expect(parseAmountToCents('-12.5')).toBe(-1250);
  });

  it('数值入参转成字符串后按同一规则解析', () => {
    expect(parseAmountToCents(3.14)).toBe(314);
    expect(parseAmountToCents(1.005)).toBe(101);
    expect(parseAmountToCents(0.1 + 0.2)).toBe(30);
    expect(parseAmountToCents(2)).toBe(200);
  });

  it('带尾巴、科学计数法、千分位、空串、横杠、null/undefined、Infinity 返回 null', () => {
    expect(parseAmountToCents('12abc')).toBeNull();
    expect(parseAmountToCents('abc')).toBeNull();
    expect(parseAmountToCents('1e3')).toBeNull();
    expect(parseAmountToCents('1,000')).toBeNull();
    expect(parseAmountToCents('')).toBeNull();
    expect(parseAmountToCents('-')).toBeNull();
    expect(parseAmountToCents(null)).toBeNull();
    expect(parseAmountToCents(undefined)).toBeNull();
    expect(parseAmountToCents(Infinity)).toBeNull();
    expect(parseAmountToCents(NaN)).toBeNull();
  });
});

describe('parseAmountInput', () => {
  it('数字字符串转数值', () => {
    expect(parseAmountInput('12.5')).toBe(12.5);
    expect(parseAmountInput(' 100 ')).toBe(100);
    expect(parseAmountInput('0')).toBe(0);
  });

  it('数值原样返回', () => {
    expect(parseAmountInput(3.14)).toBe(3.14);
    expect(parseAmountInput(0)).toBe(0);
  });

  it('空串、横杠、非数字、null/undefined、Infinity 返回 null', () => {
    expect(parseAmountInput('')).toBeNull();
    expect(parseAmountInput('-')).toBeNull();
    expect(parseAmountInput('abc')).toBeNull();
    expect(parseAmountInput('12abc')).toBeNull();
    expect(parseAmountInput('1e3')).toBeNull();
    expect(parseAmountInput(null)).toBeNull();
    expect(parseAmountInput(undefined)).toBeNull();
    expect(parseAmountInput(Infinity)).toBeNull();
  });
});

describe('isValidAmount', () => {
  it('非负数字为合法', () => {
    expect(isValidAmount('0')).toBe(true);
    expect(isValidAmount('88.88')).toBe(true);
    expect(isValidAmount(1)).toBe(true);
  });

  it('负数、空、非法为不合法', () => {
    expect(isValidAmount('-1')).toBe(false);
    expect(isValidAmount('')).toBe(false);
    expect(isValidAmount('x')).toBe(false);
    expect(isValidAmount('12abc')).toBe(false);
    expect(isValidAmount(null)).toBe(false);
  });
});

describe('roundAmount / formatAmount', () => {
  it('保留两位小数，按十进制字符串四舍五入', () => {
    // 语义变更：原实现 Number(n.toFixed(2)) 受二进制表示影响会得到 1.00 / 1.25
    expect(roundAmount('1.005')).toBe(1.01);
    expect(roundAmount(1.255)).toBe(1.26);
    expect(roundAmount('3.14159')).toBe(3.14);
    expect(roundAmount(2)).toBe(2);
    expect(formatAmount('3.14159')).toBe('3.14');
    expect(formatAmount(2)).toBe('2.00');
    expect(formatAmount('1.005')).toBe('1.01');
  });

  it('非法输入得到 0 / "0.00"', () => {
    expect(roundAmount('abc')).toBe(0);
    expect(roundAmount(null)).toBe(0);
    expect(formatAmount('')).toBe('0.00');
  });
});

describe('sumAmounts', () => {
  it('按分整数求和，无浮点漂移', () => {
    expect(sumAmounts([0.1, 0.2])).toBe(0.3);
    expect(sumAmounts([0.1, 0.2, 0.3])).toBe(0.6);
    expect(sumAmounts(['1.10', '2.20'])).toBe(3.3);
  });

  // 语义变更：逐项取整到分再相加，1.005 → 1.01、2.005 → 2.01（原实现得到 3）
  it('逐项按十进制四舍五入到分再相加', () => {
    expect(sumAmounts([1.005, 2.005])).toBe(3.02);
  });

  it('空数组为 0', () => {
    expect(sumAmounts([])).toBe(0);
  });

  it('非法值按 0 计，不中断求和', () => {
    expect(sumAmounts(['', '-', 'abc', null, undefined, '5'])).toBe(5);
    expect(sumAmounts(['12abc', '1e3', '2'])).toBe(2);
  });

  it('大额金额不丢精度', () => {
    expect(sumAmounts([1234567.89, 9876543.21])).toBe(11111111.1);
  });
});

describe('remainingAmountCents', () => {
  it('未收款金额（分）= 开票金额 - 已收款金额', () => {
    expect(remainingAmountCents(1000, 300)).toBe(70000);
    expect(remainingAmountCents('100.01', '0.01')).toBe(10000);
  });

  it('浮点漂移不影响结果：0.3 - 0.1 得 20 分', () => {
    expect(remainingAmountCents(0.3, 0.1)).toBe(20);
  });

  it('非法值按 0 计', () => {
    expect(remainingAmountCents(null, undefined)).toBe(0);
    expect(remainingAmountCents('abc', '10')).toBe(-1000);
  });
});
