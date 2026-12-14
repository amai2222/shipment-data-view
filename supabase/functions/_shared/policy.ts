// supabase/functions/_shared/policy.ts
// 访问策略表：哪些 slug 允许匿名、哪些要求管理员、各自的限速。
// 独立成模块以便单测覆盖（server.ts 一 import 就会起 HTTP 服务，不可直接测）。

import type { GuardOptions } from './guard.ts'

/**
 * 允许匿名的 slug：登录前置、企微登录/回调、公开 PDF 只读代理。
 * 其余一律要求登录 —— 未列出的新函数默认 fail-closed。
 */
export const PUBLIC_SLUGS: ReadonlySet<string> = new Set([
  'username-login',
  'work-wechat-auth',
  'work-wechat-approval',
  'pdf-proxy',
  'pdf-proxy-simple',
])

/** 需要管理员角色的 slug（角色来自服务端，绝不读 user_metadata） */
export const ADMIN_SLUGS: ReadonlySet<string> = new Set([
  'create-user',
  'update-user',
  'delete-user',
  'delete-user-v2',
  'admin-reset-password',
  'sync-menu-permissions',
  'bulk-link-logistics',
])

export const ADMIN_ROLES: readonly string[] = ['admin', 'super_admin', 'system_admin']

/** 单 IP 每分钟上限。默认 120；敏感 slug 单独收紧。 */
export const DEFAULT_RATE_LIMIT = 120
export const RATE_WINDOW_MS = 60_000

export const STRICT_RATE_LIMITS: Readonly<Record<string, number>> = {
  'username-login': 10,
  'get-tracking-token': 20,
  'qiniu-upload': 30,
  'qiniu-delete': 20,
  'export-excel': 20,
  'baidu-map-key': 60,
  'amap-geocoding': 60,
}

/** 由 slug 推导入口闸门策略 */
export function policyFor(slug: string): GuardOptions {
  const allowAnonymous = PUBLIC_SLUGS.has(slug)
  const roles = ADMIN_SLUGS.has(slug) ? [...ADMIN_ROLES] : undefined
  const limit = STRICT_RATE_LIMITS[slug] ?? DEFAULT_RATE_LIMIT
  return { allowAnonymous, roles, rate: { limit, windowMs: RATE_WINDOW_MS } }
}
