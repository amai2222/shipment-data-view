// 登录凭证跨入口交接：浏览器侧逻辑（把会话交接到另一个入口 / 从 URL fragment 接收凭证 / 企业微信自动发起）。
// 主入口和备用入口共用同一套代码，行为由构建时的环境变量决定：
//   VITE_FAST_ENTRY_ORIGIN    默认留空（主入口不跳转）。填写后：拿到登录 session 就把凭证交接给该入口
//   VITE_LEGACY_ENTRY_ORIGIN  仅备用入口设置 → 企业微信登录改走主入口，登录后把凭证交回备用入口
import type { Session } from '@supabase/supabase-js';
import { supabase } from '@/integrations/supabase/client';
import {
  encodeHandoff,
  parseHandoff,
  sanitizeReturnToOrigin,
  decideWorkWechatAutoStart,
  HANDOFF_HASH_PREFIX,
  WORK_WECHAT_SOURCE,
} from '@/lib/entryHandoff';
import type { WorkWechatAutoStartDecision } from '@/lib/entryHandoff';

export const FAST_ENTRY_ORIGIN = (import.meta.env.VITE_FAST_ENTRY_ORIGIN || '').trim().replace(/\/+$/, '');
export const LEGACY_ENTRY_ORIGIN = (import.meta.env.VITE_LEGACY_ENTRY_ORIGIN || '').trim().replace(/\/+$/, '');

// 当前标签页选择留在本入口（?stay=1）的标记
const STAY_STORAGE_KEY = 'entry_handoff_stay';
// 主入口：企业微信登录完成后要交回的备用入口 origin
const RETURN_ENTRY_STORAGE_KEY = 'zkzy_entry_return';
// 主入口：上一次自动发起企业微信授权的时间戳
const WORK_WECHAT_AUTO_START_STORAGE_KEY = 'zkzy_wecom_autostart_at';

// 模块级标记，一个页面的生命周期内只处理一次交接：
// token 自动刷新（TOKEN_REFRESHED）不会反复触发，跳转没有生效时也不会反复重试。
let handoffDone = false;

function readStorage(key: string): string | null {
  try {
    return sessionStorage.getItem(key);
  } catch {
    return null;
  }
}

function writeStorage(key: string, value: string | null): void {
  try {
    if (value === null) sessionStorage.removeItem(key);
    else sessionStorage.setItem(key, value);
  } catch {
    // sessionStorage 不可用（隐私模式等）：不记标记，功能退化为只看 URL 参数
  }
}

function isStayRequested(): boolean {
  const fromUrl = new URLSearchParams(window.location.search).get('stay') === '1';
  if (fromUrl) {
    // 登录成功后路由跳转会丢掉 ?stay=1，记到 sessionStorage，刷新页面仍然留在当前入口（登出时清除）
    writeStorage(STAY_STORAGE_KEY, '1');
  }
  return fromUrl || readStorage(STAY_STORAGE_KEY) === '1';
}

/** 登出时调用：下一次登录重新按 URL 是否带 ?stay=1 决定去留 */
export function clearEntryHandoffStay(): void {
  writeStorage(STAY_STORAGE_KEY, null);
}

/**
 * 主入口：带着 ?source=work_wechat&return_to=<备用入口origin> 进来时记下交回目标。
 * 企业微信授权往返之后地址里不再有 return_to，所以存在 sessionStorage（只对本标签页有效，
 * 其他标签页里的普通用户不受影响）。只在"本次页面加载带 source=work_wechat"时才启用交回，
 * 登录成功后地址栏参数会被清掉，所以必须在加载时确定，不能等到登录事件里再看 URL。
 */
let returnEntryOrigin: string | null = null;
{
  const search = new URLSearchParams(window.location.search);
  if (search.get('source') === WORK_WECHAT_SOURCE) {
    const requested = search.has('return_to')
      ? sanitizeReturnToOrigin(search.get('return_to'))
      : sanitizeReturnToOrigin(readStorage(RETURN_ENTRY_STORAGE_KEY));
    if (requested && requested !== window.location.origin) {
      writeStorage(RETURN_ENTRY_STORAGE_KEY, requested);
      returnEntryOrigin = requested;
    }
  }
}

/**
 * 交接发送。两种来源，都是把会话凭证放到目标入口 /auth 的 URL fragment 里跳过去（凭证不会随请求发到服务器）：
 *   1. 企业微信回流：备用入口 → 主入口完成企业微信登录 → 交回备用入口（见上面的 returnEntryOrigin）
 *   2. VITE_FAST_ENTRY_ORIGIN 非空的构建：任何登录成功都交接到该入口（?stay=1 可留在当前入口）
 */
export function handoffSession(session: Session): void {
  if (handoffDone) return;
  const target = returnEntryOrigin || FAST_ENTRY_ORIGIN;
  // 没有交接目标，或配置有误（把目标配成了自己，继续交接会来回跳）时不交接
  if (!target || target === window.location.origin) return;
  if (!returnEntryOrigin && isStayRequested()) return;
  handoffDone = true;
  if (returnEntryOrigin) {
    returnEntryOrigin = null;
    writeStorage(RETURN_ENTRY_STORAGE_KEY, null);
  }
  console.log('登录成功，正在把登录状态交接到:', target);
  window.location.replace(
    `${target}/auth${HANDOFF_HASH_PREFIX}${encodeHandoff({
      access_token: session.access_token,
      refresh_token: session.refresh_token,
      expires_at: session.expires_at,
      path: window.location.pathname,
    })}`,
  );
}

/**
 * 交接接收（任何构建都支持，URL 不带 #handoff= 时什么都不做）。
 * 在应用读取会话之前调用：写入交接来的会话，再用 history.replaceState 去掉 hash 并回到 payload.path，
 * 不触发整页跳转。凭证无效或格式非法时同样去掉 hash，停在登录页。
 */
export async function consumeEntryHandoff(): Promise<void> {
  const hash = window.location.hash;
  if (!hash.startsWith(HANDOFF_HASH_PREFIX)) return;
  // 本页面是接收方，之后即使配置了交接目标也不再往外发，避免来回跳
  handoffDone = true;

  const payload = parseHandoff(hash);
  let accepted = false;
  if (payload) {
    try {
      const { error } = await supabase.auth.setSession({
        access_token: payload.access_token,
        refresh_token: payload.refresh_token,
      });
      accepted = !error;
    } catch {
      accepted = false;
    }
  }
  if (!accepted) {
    console.warn('登录凭证交接失败，请重新登录');
  } else {
    console.log('登录凭证交接成功，回到路径:', payload.path);
  }
  // 不论成败都把 hash 从地址栏和历史记录里去掉
  window.history.replaceState({}, '', accepted ? payload.path : window.location.pathname + window.location.search);
}

/**
 * 主入口：到达 /auth?source=work_wechat 且没有授权码时，判断是否自动发起企业微信授权。
 * 返回 'start' 表示应当发起（已记下发起时间）；'recent' 表示 60 秒内发起过，不再自动发起；
 * 'error' 表示企业微信返回了错误/被拒绝，不再自动发起（已解除"刚发起过"的标记，手动点击仍可重试）。
 */
export function claimWorkWechatAutoStart(): WorkWechatAutoStartDecision {
  const search = new URLSearchParams(window.location.search);
  const decision = decideWorkWechatAutoStart({
    source: search.get('source'),
    hasCode: search.has('code'),
    hasError: ['auth_error', 'error', 'error_description'].some(key => search.has(key)),
    lastStartedAt: Number(readStorage(WORK_WECHAT_AUTO_START_STORAGE_KEY)),
    now: Date.now(),
  });
  if (decision === 'start') writeStorage(WORK_WECHAT_AUTO_START_STORAGE_KEY, String(Date.now()));
  if (decision === 'error') writeStorage(WORK_WECHAT_AUTO_START_STORAGE_KEY, null);
  return decision;
}

/** 企业微信已带着授权码回来：解除"刚自动发起过"的标记 */
export function clearWorkWechatAutoStart(): void {
  writeStorage(WORK_WECHAT_AUTO_START_STORAGE_KEY, null);
}
