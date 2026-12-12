import { describe, it, expect } from 'vitest';
import {
  encodeHandoff,
  parseHandoff,
  sanitizeHandoffPath,
  sanitizeReturnToOrigin,
  decideWorkWechatAutoStart,
  HANDOFF_HASH_PREFIX,
  WORK_WECHAT_AUTO_START_INTERVAL_MS,
} from './entryHandoff';

const TOKEN_A = 'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjMifQ.abcDEF123-_';
const TOKEN_R = 'a-fresh-refresh-token/+=';
const FULL = 'eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjE5OTk5OTk5OTl9.sig';

describe('encodeHandoff / parseHandoff', () => {
  it('正常编解码往返', () => {
    const payload = { access_token: TOKEN_A, refresh_token: TOKEN_R, expires_at: 1893456000, path: '/projects' };
    const encoded = encodeHandoff(payload);

    expect(encoded).toMatch(/^[A-Za-z0-9+/]+=*$/); // 标准 base64，可直接放进 URL
    expect(encoded).not.toContain('%'); // 外层不再有需要转义的字符
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}${encoded}`)).toEqual(payload);
  });

  it('编码格式符合约定：base64(encodeURIComponent(JSON))', () => {
    const payload = { access_token: TOKEN_A, refresh_token: TOKEN_R, expires_at: 1893456000, path: '/projects' };
    const decoded = decodeURIComponent(new TextDecoder().decode(
      Uint8Array.from(atob(encodeHandoff(payload)), c => c.charCodeAt(0)),
    ));
    expect(JSON.parse(decoded)).toEqual(payload);
  });

  it('中文路径往返', () => {
    const encoded = encodeHandoff({ access_token: FULL, refresh_token: TOKEN_R, path: '/项目/运单 维护' });
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}${encoded}`)).toEqual({
      access_token: FULL,
      refresh_token: TOKEN_R,
      expires_at: undefined,
      path: '/项目/运单 维护',
    });
  });

  it('省略 path 时默认回到首页', () => {
    const encoded = encodeHandoff({ access_token: FULL, refresh_token: TOKEN_R });
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}${encoded}`)?.path).toBe('/');
  });

  it('非 base64 字符串返回 null', () => {
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}不是base64!!`)).toBeNull();
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}%E4%B8%AD%E6%96%87`)).toBeNull(); // 被 URI 转义过的中文，不是 base64
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}a`)).toBeNull(); // 长度非法
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}@@@@`)).toBeNull();
  });

  it('base64 合法但内容不是合法 JSON 时返回 null', () => {
    const garbage = btoa('not-json-at-all');
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}${garbage}`)).toBeNull();
    // URI 编码非法（孤立的 %）
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}${btoa('%E4%B8%A%ZZ')}`)).toBeNull();
    // 不是 UTF-8 字节
    const bad = btoa(String.fromCharCode(0xff, 0xfe, 0xfd));
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}${bad}`)).toBeNull();
    // JSON 合法但不是对象
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}${btoa(encodeURIComponent('[1,2,3]'))}`)).toBeNull();
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}${btoa(encodeURIComponent('null'))}`)).toBeNull();
  });

  it('缺少凭证字段时返回 null', () => {
    const enc = (obj: unknown) => `${HANDOFF_HASH_PREFIX}${btoa(encodeURIComponent(JSON.stringify(obj)))}`;
    expect(parseHandoff(enc({}))).toBeNull();
    expect(parseHandoff(enc({ access_token: FULL }))).toBeNull();
    expect(parseHandoff(enc({ refresh_token: TOKEN_R }))).toBeNull();
    expect(parseHandoff(enc({ access_token: '', refresh_token: TOKEN_R }))).toBeNull();
    expect(parseHandoff(enc({ access_token: FULL, refresh_token: '' }))).toBeNull();
    expect(parseHandoff(enc({ access_token: 123, refresh_token: TOKEN_R }))).toBeNull();
    expect(parseHandoff(enc({ access_token: FULL, refresh_token: null }))).toBeNull();
  });

  it('不是交接 hash 或为空时返回 null', () => {
    expect(parseHandoff('')).toBeNull();
    expect(parseHandoff('#/projects')).toBeNull();
    expect(parseHandoff('#access_token=abc&refresh_token=def')).toBeNull();
    expect(parseHandoff(HANDOFF_HASH_PREFIX)).toBeNull();
    expect(parseHandoff(`${HANDOFF_HASH_PREFIX}   `)).toBeNull();
  });

  it('expires_at 非法时被忽略', () => {
    const enc = (expires_at: unknown) =>
      `${HANDOFF_HASH_PREFIX}${btoa(encodeURIComponent(JSON.stringify({ access_token: FULL, refresh_token: TOKEN_R, expires_at })))}`;
    expect(parseHandoff(enc('1893456000'))?.expires_at).toBeUndefined();
    expect(parseHandoff(enc(null))?.expires_at).toBeUndefined();
    expect(parseHandoff(enc(1893456000))?.expires_at).toBe(1893456000);
  });

  it('payload 里的 path 不可信：非同站路径一律回到首页', () => {
    const enc = (path: unknown) =>
      `${HANDOFF_HASH_PREFIX}${btoa(encodeURIComponent(JSON.stringify({ access_token: FULL, refresh_token: TOKEN_R, path })))}`;
    expect(parseHandoff(enc('https://evil.example/'))?.path).toBe('/');
    expect(parseHandoff(enc('//evil.example/'))?.path).toBe('/');
    expect(parseHandoff(enc('/\\evil.example/'))?.path).toBe('/');
    expect(parseHandoff(enc('/auth'))?.path).toBe('/');
    expect(parseHandoff(enc('/auth/?source=work_wechat'))?.path).toBe('/');
    expect(parseHandoff(enc('/projects?page=2'))?.path).toBe('/projects?page=2');
  });
});

describe('sanitizeHandoffPath', () => {
  it('保留同站路径', () => {
    expect(sanitizeHandoffPath('/')).toBe('/');
    expect(sanitizeHandoffPath('/projects/123?page=2#tab')).toBe('/projects/123?page=2#tab');
  });

  it('拒绝会被解析成跨站地址或包含控制字符的路径', () => {
    expect(sanitizeHandoffPath('/')).toBe('/');
    expect(sanitizeHandoffPath('/\\evil.example')).toBe('/');
    expect(sanitizeHandoffPath('/a\u0000b')).toBe('/');
    expect(sanitizeHandoffPath('/a\nb')).toBe('/');
  });

  it('非字符串或非绝对路径回到首页', () => {
    expect(sanitizeHandoffPath(undefined)).toBe('/');
    expect(sanitizeHandoffPath(123)).toBe('/');
    expect(sanitizeHandoffPath('projects')).toBe('/');
    expect(sanitizeHandoffPath('')).toBe('/');
    expect(sanitizeHandoffPath('/authorization')).toBe('/authorization'); // 只排除登录页本身
  });
});

describe('sanitizeReturnToOrigin（企业微信回流目标）', () => {
  it('接受白名单主机的 http(s) 纯 origin，规范化为 origin', () => {
    expect(sanitizeReturnToOrigin('https://47.102.24.92:9025')).toBe('https://47.102.24.92:9025');
    expect(sanitizeReturnToOrigin('http://47.102.24.92:9025')).toBe('http://47.102.24.92:9025');
    expect(sanitizeReturnToOrigin('https://ynzkzy.325218.xyz')).toBe('https://ynzkzy.325218.xyz');
    expect(sanitizeReturnToOrigin('http://localhost:8095')).toBe('http://localhost:8095');
    expect(sanitizeReturnToOrigin('http://LOCALHOST:8095/')).toBe('http://localhost:8095');
  });

  it('拒绝非白名单主机（凭证不能被转发到别处）', () => {
    expect(sanitizeReturnToOrigin('https://evil.example')).toBeNull();
    expect(sanitizeReturnToOrigin('https://47.102.24.92.evil.example')).toBeNull();
    expect(sanitizeReturnToOrigin('https://localhost.evil.example')).toBeNull();
    expect(sanitizeReturnToOrigin('https://evil.325218.xyz')).toBeNull();
    expect(sanitizeReturnToOrigin('http://localhost:8095@evil.example')).toBeNull();
    expect(sanitizeReturnToOrigin('https://user:pw@47.102.24.92:9025')).toBeNull();
  });

  it('拒绝非 http(s) 协议、带路径/参数/fragment 或根本不是地址的值', () => {
    expect(sanitizeReturnToOrigin('javascript:alert(1)')).toBeNull();
    expect(sanitizeReturnToOrigin('data:text/html,1')).toBeNull();
    expect(sanitizeReturnToOrigin('ftp://47.102.24.92')).toBeNull();
    expect(sanitizeReturnToOrigin('https://47.102.24.92:9025/auth')).toBeNull();
    expect(sanitizeReturnToOrigin('https://47.102.24.92:9025?stay=1')).toBeNull();
    expect(sanitizeReturnToOrigin('https://47.102.24.92:9025#x')).toBeNull();
    expect(sanitizeReturnToOrigin('47.102.24.92:9025')).toBeNull();
    expect(sanitizeReturnToOrigin('')).toBeNull();
    expect(sanitizeReturnToOrigin(null)).toBeNull();
    expect(sanitizeReturnToOrigin(undefined)).toBeNull();
    expect(sanitizeReturnToOrigin(47)).toBeNull();
  });
});

describe('decideWorkWechatAutoStart（到达即自动发起企业微信授权）', () => {
  const NOW = 1_000_000_000;
  const args = (overrides: Partial<Parameters<typeof decideWorkWechatAutoStart>[0]> = {}) => ({
    source: 'work_wechat',
    hasCode: false,
    hasError: false,
    lastStartedAt: 0,
    now: NOW,
    ...overrides,
  });

  it('带 source=work_wechat 且没有授权码时发起', () => {
    expect(decideWorkWechatAutoStart(args())).toBe('start');
    expect(decideWorkWechatAutoStart(args({ lastStartedAt: Number.NaN }))).toBe('start');
  });

  it('已有授权码（授权回调）或不是企业微信来源时不属于自动发起', () => {
    expect(decideWorkWechatAutoStart(args({ hasCode: true }))).toBe('none');
    expect(decideWorkWechatAutoStart(args({ source: null }))).toBe('none');
    expect(decideWorkWechatAutoStart(args({ source: 'other' }))).toBe('none');
  });

  it('企业微信返回错误/被拒绝时不再自动发起', () => {
    expect(decideWorkWechatAutoStart(args({ hasError: true }))).toBe('error');
    expect(decideWorkWechatAutoStart(args({ hasError: true, lastStartedAt: NOW - 1 }))).toBe('error');
  });

  it('60 秒内发起过不再重复发起，满 60 秒后可以再次发起', () => {
    expect(decideWorkWechatAutoStart(args({ lastStartedAt: NOW - 1 }))).toBe('recent');
    expect(decideWorkWechatAutoStart(args({ lastStartedAt: NOW - (WORK_WECHAT_AUTO_START_INTERVAL_MS - 1) }))).toBe('recent');
    expect(decideWorkWechatAutoStart(args({ lastStartedAt: NOW - WORK_WECHAT_AUTO_START_INTERVAL_MS }))).toBe('start');
    expect(WORK_WECHAT_AUTO_START_INTERVAL_MS).toBe(60_000);
  });
});
