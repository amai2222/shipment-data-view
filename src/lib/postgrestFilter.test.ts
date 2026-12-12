import { describe, it, expect } from 'vitest';
import { escapeOrValue, buildIlikeOrFilter } from './postgrestFilter';

describe('escapeOrValue', () => {
  it('普通关键字原样保留', () => {
    expect(escapeOrValue('京A12345')).toBe('京A12345');
    expect(escapeOrValue('张 三')).toBe('张 三');
  });

  it('剔除双引号、反斜杠、逗号、圆括号', () => {
    expect(escapeOrValue('a"b')).toBe('ab');
    expect(escapeOrValue('a\\b')).toBe('ab');
    expect(escapeOrValue('a,b')).toBe('ab');
    expect(escapeOrValue('a(b)c')).toBe('abc');
    expect(escapeOrValue('",)()\\')).toBe('');
  });

  it('无法借保留字符追加或改写过滤条件', () => {
    const injected = escapeOrValue('x%,id.not.is.null,');
    expect(injected).not.toContain(',');
    expect(injected).not.toContain('(');
    expect(injected).toBe('x%id.not.is.null');
  });

  it('去掉首尾空白，空串得到空串', () => {
    expect(escapeOrValue('  abc  ')).toBe('abc');
    expect(escapeOrValue('')).toBe('');
  });
});

describe('buildIlikeOrFilter', () => {
  it('每个字段生成一段 ilike，用逗号连接', () => {
    expect(buildIlikeOrFilter('京A', ['auto_number', 'license_plate'])).toBe(
      'auto_number.ilike.%京A%,license_plate.ilike.%京A%',
    );
  });

  it('关键字里的保留字符先被剔除', () => {
    expect(buildIlikeOrFilter('a,b(c)', ['name'])).toBe('name.ilike.%abc%');
  });

  it('空关键字得到只含通配符的匹配', () => {
    expect(buildIlikeOrFilter('', ['name'])).toBe('name.ilike.%%');
  });
});
