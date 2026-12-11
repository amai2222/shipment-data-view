import { describe, it, expect } from 'vitest';
import {
  parseAmountInput,
  isValidAmount,
  roundAmount,
  formatAmount,
  sumAmounts,
} from './money';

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
    expect(isValidAmount(null)).toBe(false);
  });
});

describe('roundAmount / formatAmount', () => {
  it('保留两位小数，与 parseFloat(x.toFixed(2)) 一致', () => {
    expect(roundAmount('1.005')).toBe(parseFloat((1.005).toFixed(2)));
    expect(roundAmount(1.255)).toBe(parseFloat((1.255).toFixed(2)));
    expect(roundAmount('3.14159')).toBe(3.14);
    expect(roundAmount(2)).toBe(2);
    expect(formatAmount('3.14159')).toBe('3.14');
    expect(formatAmount(2)).toBe('2.00');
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
    // 逐项取整到分再相加
    expect(sumAmounts([1.005, 2.005])).toBe(3);
  });

  it('空数组为 0', () => {
    expect(sumAmounts([])).toBe(0);
  });

  it('非法值按 0 计，不中断求和', () => {
    expect(sumAmounts(['', '-', 'abc', null, undefined, '5'])).toBe(5);
  });

  it('大额金额不丢精度', () => {
    expect(sumAmounts([1234567.89, 9876543.21])).toBe(11111111.1);
  });
});
