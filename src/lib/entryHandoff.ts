// 登录凭证跨入口交接（纯函数，不依赖浏览器对象或 Supabase，便于单测）。
//
// 旧入口（慢）登录成功后，把会话凭证带到快速入口（另一个 origin，localStorage 不共享）：
//   window.location.replace(FAST + '/auth#handoff=' + payload)
//   payload = base64(encodeURIComponent(JSON.stringify({ access_token, refresh_token, expires_at, path })))
// 凭证放在 URL fragment 里，不会随请求发到服务器。

export interface HandoffPayload {
  access_token: string;
  refresh_token: string;
  expires_at?: number;
  /** 交接完成后要回到的同站路径，默认 '/' */
  path?: string;
}

/** URL fragment 里交接凭证的前缀 */
export const HANDOFF_HASH_PREFIX = '#handoff=';

const DEFAULT_PATH = '/';

function bytesToBase64(bytes: Uint8Array): string {
  let binary = '';
  const chunkSize = 0x8000;
  for (let i = 0; i < bytes.length; i += chunkSize) {
    binary += String.fromCharCode.apply(null, Array.from(bytes.subarray(i, i + chunkSize)));
  }
  return btoa(binary);
}

function base64ToBytes(base64: string): Uint8Array | null {
  let binary: string;
  try {
    binary = atob(base64);
  } catch {
    return null;
  }
  const bytes = new Uint8Array(binary.length);
  for (let i = 0; i < binary.length; i++) {
    bytes[i] = binary.charCodeAt(i);
  }
  return bytes;
}

function hasControlChar(path: string): boolean {
  for (const ch of path) {
    const code = ch.charCodeAt(0);
    if (code < 0x20 || code === 0x7f) return true;
  }
  return false;
}

/**
 * 只接受同站绝对路径（以单个 / 开头）。
 * `//host`、`/\host` 会被浏览器解析成跨站地址，必须拒绝；登录页 /auth 在登录完成后没有意义，回到首页。
 */
export function sanitizeHandoffPath(path: unknown): string {
  if (typeof path !== 'string' || !/^\/(?![/\\])/.test(path) || hasControlChar(path)) {
    return DEFAULT_PATH;
  }
  const pathname = path.split(/[?#]/)[0].replace(/\/+$/, '');
  return pathname === '/auth' ? DEFAULT_PATH : path;
}

/** 把会话凭证编码成可放进 URL fragment 的字符串 */
export function encodeHandoff(payload: HandoffPayload): string {
  const json = JSON.stringify({
    access_token: payload.access_token,
    refresh_token: payload.refresh_token,
    expires_at: payload.expires_at,
    path: sanitizeHandoffPath(payload.path),
  });
  return bytesToBase64(new TextEncoder().encode(encodeURIComponent(json)));
}

/**
 * 解析 location.hash（形如 `#handoff=<payload>`）。
 * 不是交接 hash、base64 / JSON / URI 编码非法或缺少凭证字段时返回 null，调用方静默清掉 hash。
 */
export function parseHandoff(hash: string): HandoffPayload | null {
  if (!hash.startsWith(HANDOFF_HASH_PREFIX)) return null;
  const encoded = hash.slice(HANDOFF_HASH_PREFIX.length).trim();
  if (!encoded) return null;
  const bytes = base64ToBytes(encoded);
  if (!bytes) return null;
  try {
    const json = new TextDecoder('utf-8', { fatal: true }).decode(bytes);
    const data = JSON.parse(decodeURIComponent(json));
    if (!data || typeof data !== 'object') return null;
    const { access_token, refresh_token, expires_at } = data;
    if (typeof access_token !== 'string' || !access_token) return null;
    if (typeof refresh_token !== 'string' || !refresh_token) return null;
    return {
      access_token,
      refresh_token,
      expires_at: typeof expires_at === 'number' && Number.isFinite(expires_at) ? expires_at : undefined,
      path: sanitizeHandoffPath(data.path),
    };
  } catch {
    return null;
  }
}

// ---------- 企业微信登录经主入口回流到备用入口 ----------

/** 允许作为回跳目标（备用入口）的主机；登录凭证只会被转发到这些 origin */
const RETURN_ENTRY_HOSTS = ['47.102.24.92', 'ynzkzy.325218.xyz', 'localhost'];

/**
 * 校验主入口地址里的 return_to（备用入口 origin）。
 * 凭证会被转发到这个地址，所以只接受 http(s) + 白名单主机 + 不带路径/参数/用户信息的纯 origin，其余一律返回 null。
 */
export function sanitizeReturnToOrigin(value: unknown): string | null {
  if (typeof value !== 'string' || !value) return null;
  let url: URL;
  try {
    url = new URL(value);
  } catch {
    return null;
  }
  if (url.protocol !== 'https:' && url.protocol !== 'http:') return null;
  if (url.username || url.password || url.pathname !== '/' || url.search || url.hash) return null;
  if (!RETURN_ENTRY_HOSTS.includes(url.hostname)) return null;
  return url.origin;
}

/** 企业微信登录来源标记（URL 参数 source 的值） */
export const WORK_WECHAT_SOURCE = 'work_wechat';

/** 同一标签页内两次"自动发起企业微信授权"的最小间隔 */
export const WORK_WECHAT_AUTO_START_INTERVAL_MS = 60_000;

export type WorkWechatAutoStartDecision = 'start' | 'recent' | 'error' | 'none';

/**
 * 是否自动发起企业微信授权：带 source=work_wechat 且没有授权码时发起；
 * 企业微信返回错误/被拒绝、或 60 秒内刚发起过时不再发起（否则会和企业微信之间来回跳）。
 */
export function decideWorkWechatAutoStart(args: {
  source: string | null;
  hasCode: boolean;
  hasError: boolean;
  lastStartedAt: number;
  now: number;
}): WorkWechatAutoStartDecision {
  if (args.source !== WORK_WECHAT_SOURCE || args.hasCode) return 'none';
  if (args.hasError) return 'error';
  if (args.now - args.lastStartedAt < WORK_WECHAT_AUTO_START_INTERVAL_MS) return 'recent';
  return 'start';
}
