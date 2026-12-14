// supabase/functions/_shared/guard.ts
// 统一入口闸门：IP 限速 + 登录 / 角色校验。
// 由 server.ts 在 dispatch 前调用，单点覆盖全部函数 —— 各函数自身代码无需改动，
// 新增函数默认 fail-closed（不在 PUBLIC 白名单即要求登录），避免"漏加鉴权 = 裸奔"。

// 版本钉死 2.50.5：与各函数锁定的版本一致，避免 @2 浮动到新版本后在
// 运行时热路径上触发额外下载 / 类型漂移。
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2.50.5'
import { requireUser, requireRole, getCorsHeaders } from './auth.ts'

/**
 * 取客户端真实 IP。
 * 链路：Cloudflare -> cloudflared(127.0.0.1) -> nginx/deno。
 * 因此优先读 CF-Connecting-IP，其次 X-Forwarded-For 首段。
 */
export function clientIp(req: Request): string {
  const cf = req.headers.get('cf-connecting-ip')
  if (cf && cf.trim()) return cf.trim()
  const xff = req.headers.get('x-forwarded-for')
  if (xff) {
    const first = xff.split(',')[0]?.trim()
    if (first) return first
  }
  const real = req.headers.get('x-real-ip')
  if (real && real.trim()) return real.trim()
  return 'unknown'
}

// ==================== 滑动窗口限速（进程内） ====================

const buckets = new Map<string, number[]>()

export interface RateResult {
  ok: boolean
  retryAfter: number
  remaining: number
}

/**
 * 对 key 在 windowMs 窗口内限制 limit 次。
 * 超限返回 ok:false 与建议的 Retry-After 秒数。
 */
export function rateLimit(key: string, limit: number, windowMs: number): RateResult {
  const now = Date.now()
  const arr = (buckets.get(key) ?? []).filter((t) => now - t < windowMs)
  if (arr.length >= limit) {
    const oldest = arr[0] ?? now
    const retryAfter = Math.max(1, Math.ceil((windowMs - (now - oldest)) / 1000))
    buckets.set(key, arr)
    return { ok: false, retryAfter, remaining: 0 }
  }
  arr.push(now)
  buckets.set(key, arr)
  return { ok: true, retryAfter: 0, remaining: Math.max(0, limit - arr.length) }
}

let lastSweep = 0
/** 定期清理过期桶，避免长跑内存增长。最多每 60 秒扫一次。 */
export function sweepBuckets(keepWindowMs = 600_000): void {
  const now = Date.now()
  if (now - lastSweep < 60_000) return
  lastSweep = now
  for (const [k, arr] of buckets) {
    const kept = arr.filter((t) => now - t < keepWindowMs)
    if (kept.length === 0) buckets.delete(k)
    else buckets.set(k, kept)
  }
}

/** 仅用于测试 / 运维排查 */
export function bucketSize(): number {
  return buckets.size
}

export function tooManyRequests(retryAfter: number, req: Request): Response {
  return new Response(
    JSON.stringify({ error: '请求过于频繁，请稍后重试', code: 'RATE_LIMITED' }),
    {
      status: 429,
      headers: {
        ...getCorsHeaders(req),
        'Content-Type': 'application/json',
        'Retry-After': String(retryAfter),
      },
    },
  )
}

// ==================== 鉴权 ====================

interface AdminLike {
  auth: { getUser: (t: string) => Promise<{ data: { user: unknown } | null; error: unknown }> }
  from: (t: string) => unknown
}

let cachedAdmin: AdminLike | null = null

function adminClient(): AdminLike {
  if (cachedAdmin) return cachedAdmin
  cachedAdmin = createClient(
    Deno.env.get('SUPABASE_URL') ?? '',
    Deno.env.get('SUPABASE_SERVICE_ROLE_KEY') ?? '',
    { auth: { autoRefreshToken: false, persistSession: false } },
  ) as unknown as AdminLike
  return cachedAdmin
}

export interface GuardOptions {
  /** 允许匿名访问（仅登录前置 / 回调 / 公开只读代理） */
  allowAnonymous?: boolean
  /** 需要的角色（任一命中即可）。不传则只要求登录。 */
  roles?: string[]
  /** 该 slug 的限速（默认由调用方给全局值） */
  rate?: { limit: number; windowMs: number }
}

/** 仅测试用：注入桩件替换默认 admin client */
export function __setAdminForTest(client: unknown): void {
  cachedAdmin = client as AdminLike | null
}

/**
 * 执行闸门。返回 Response 表示应当直接短路返回；返回 null 表示放行。
 * 注意：OPTIONS 预检必须在调用方提前返回，不进这里。
 */
export async function guardRequest(req: Request, opts: GuardOptions = {}): Promise<Response | null> {
  sweepBuckets()

  if (opts.rate && opts.rate.limit > 0) {
    const key = `rl:${clientIp(req)}`
    const r = rateLimit(key, opts.rate.limit, opts.rate.windowMs)
    if (!r.ok) return tooManyRequests(r.retryAfter, req)
  }

  if (opts.allowAnonymous) return null

  const auth = await requireUser(req, adminClient() as never)
  if (!auth.ok) return auth.res

  if (opts.roles && opts.roles.length > 0) {
    const roleCheck = requireRole(auth.user, opts.roles, { resolvedRole: auth.role, req })
    if (!roleCheck.ok) return roleCheck.res
  }

  return null
}
