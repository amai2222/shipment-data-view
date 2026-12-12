import { describe, it, expect } from 'vitest';
import { normalizeTrackingNumbers, normalizePlatformNames } from './externalTracking';

describe('normalizeTrackingNumbers：三种历史存储形态归一化成同一个一维数组', () => {
  it('用 | 分组的字符串数组', () => {
    expect(normalizeTrackingNumbers(['A|B', 'C'])).toEqual(['A', 'B', 'C']);
  });

  it('二维数组（表单解析出来的形状）', () => {
    expect(normalizeTrackingNumbers([['A', 'B'], ['C']])).toEqual(['A', 'B', 'C']);
  });

  it('PlatformTracking 对象数组', () => {
    expect(normalizeTrackingNumbers([{ trackingNumbers: ['A', 'B'] }, { trackingNumbers: ['C'] }])).toEqual(['A', 'B', 'C']);
  });

  it('三种形态表示同一批运单号时结果相同（比较时不会被误判为有变化）', () => {
    const viaStrings = JSON.stringify(normalizeTrackingNumbers(['A|B', 'C']));
    const viaNested = JSON.stringify(normalizeTrackingNumbers([['A', 'B'], ['C']]));
    const viaObjects = JSON.stringify(normalizeTrackingNumbers([{ trackingNumbers: ['A', 'B'] }, { trackingNumbers: ['C'] }]));
    expect(viaStrings).toBe(viaNested);
    expect(viaNested).toBe(viaObjects);
  });

  it('去掉首尾空白和空项', () => {
    expect(normalizeTrackingNumbers([[' A ', '', 'B '], []])).toEqual(['A', 'B']);
    expect(normalizeTrackingNumbers([' A|B|'])).toEqual(['A', 'B']);
  });

  it('清空后与原有值不同：空数组、null、undefined 都归一化为 []', () => {
    expect(normalizeTrackingNumbers([])).toEqual([]);
    expect(normalizeTrackingNumbers(null)).toEqual([]);
    expect(normalizeTrackingNumbers(undefined)).toEqual([]);
    expect(normalizeTrackingNumbers('A|B')).toEqual([]);
    expect(JSON.stringify(normalizeTrackingNumbers([]))).not.toBe(JSON.stringify(normalizeTrackingNumbers(['A'])));
  });

  it('无法识别的项被忽略，不抛错', () => {
    expect(normalizeTrackingNumbers([123, null, { foo: 'bar' }])).toEqual([]);
  });
});

describe('normalizePlatformNames', () => {
  it('只保留非空字符串并去掉首尾空白', () => {
    expect(normalizePlatformNames([' 中科智运 ', '', '  ', '运满满'])).toEqual(['中科智运', '运满满']);
  });

  it('非数组、非字符串项得到空数组 / 被忽略', () => {
    expect(normalizePlatformNames(null)).toEqual([]);
    expect(normalizePlatformNames(undefined)).toEqual([]);
    expect(normalizePlatformNames('中科智运')).toEqual([]);
    expect(normalizePlatformNames([1, null, '运满满'])).toEqual(['运满满']);
  });

  it('清空后与原有值不同', () => {
    expect(JSON.stringify(normalizePlatformNames([]))).not.toBe(JSON.stringify(normalizePlatformNames(['中科智运'])));
  });
});
