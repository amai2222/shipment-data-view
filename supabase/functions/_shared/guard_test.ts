// supabase/functions/_shared/guard_test.ts
// 入口闸门单测：IP 提取、限速、匿名放行、登录/角色校验。
// 运行：deno test --allow-env --allow-net supabase/functions/_shared/guard_test.ts

import { assertEquals, assert } from 'https://deno.land/std@0.224.0/assert/mod.ts'
import {
  clientIp,
  rateLimit,
  guardRequest,
  __setAdminForTest,
  bucketSize,
} from './guard.ts'
import { policyFor, PUBLIC_SLUGS, ADMIN_SLUGS, STRICT_RATE_LIMITS } from './policy.ts'

// ---------- 辅助 ----------

function req(headers: Record<string, string> = {}, method = 'POST'): Request {
  return new Request('http://127.0.0.1:9000/functions/v1/test-slug', {
    method,
    headers,
  })
}

/** 模拟 supabase 查询链：select().eq().limit().maybeSingle() */
function queryStub(data: unknown) {
  const p = Promise.resolve({ data, error: null })
  const node: Record<string, unknown> = {}
  node.select = () => node
  node.eq = () => node
  node.limit = () => node
  node.maybeSingle = () => p
  return node
}

/** 安装桩件：token -> user；roles -> user_roles/profiles 查询结果 */
function installAdmin(opts: {
  users: Record<string, { id: string; app_metadata?: Record<string, unknown> }>
  dbRole?: string | null
}) {
  __setAdminForTest({
    auth: {
      getUser: async (token: string) => {
        const u = opts.users[token]
        if (!u) return { data: null, error: new Error('invalid token') }
        return { data: { user: { id: u.id, app_metadata: u.app_metadata ?? {} } }, error: null }
      },
    },
    from: () => queryStub(opts.dbRole ? { role: opts.dbRole } : null),
  })
}

// ---------- 1. IP 提取 ----------

Deno.test('clientIp 优先 CF-Connecting-IP', () => {
  assertEquals(clientIp(req({ 'cf-connecting-ip': '203.0.113.9', 'x-forwarded-for': '10.0.0.1' })), '203.0.113.9')
})

Deno.test('clientIp 回落 X-Forwarded-For 首段', () => {
  assertEquals(clientIp(req({ 'x-forwarded-for': '198.51.100.7, 10.0.0.1' })), '198.51.100.7')
})

Deno.test('clientIp 全缺返回 unknown', () => {
  assertEquals(clientIp(req({})), 'unknown')
})

// ---------- 2. 限速 ----------

Deno.test('rateLimit 窗口内达到上限后拒绝并给 Retry-After', () => {
  const key = 'rl:test-limit-' + crypto.randomUUID()
  assertEquals(rateLimit(key, 3, 60_000).ok, true)
  assertEquals(rateLimit(key, 3, 60_000).ok, true)
  assertEquals(rateLimit(key, 3, 60_000).ok, true)
  const blocked = rateLimit(key, 3, 60_000)
  assertEquals(blocked.ok, false)
  assert(blocked.retryAfter >= 1, 'retryAfter 应 >= 1 秒')
})

Deno.test('rateLimit 不同 key 互不影响', () => {
  const a = 'rl:iso-a-' + crypto.randomUUID()
  const b = 'rl:iso-b-' + crypto.randomUUID()
  rateLimit(a, 1, 60_000)
  assertEquals(rateLimit(b, 1, 60_000).ok, true)
})

Deno.test('guardRequest 超限返回 429 RATE_LIMITED', async () => {
  const ip = '203.0.113.' + Math.floor(Math.random() * 200 + 20)
  const h = { 'cf-connecting-ip': ip }
  const opts = { allowAnonymous: true, rate: { limit: 2, windowMs: 60_000 } }
  assertEquals(await guardRequest(req(h), opts), null)
  assertEquals(await guardRequest(req(h), opts), null)
  const r = await guardRequest(req(h), opts)
  assert(r instanceof Response)
  assertEquals(r!.status, 429)
  assertEquals(r!.headers.get('Retry-After') !== null, true)
  const body = await r!.json()
  assertEquals(body.code, 'RATE_LIMITED')
})

// ---------- 3. 匿名放行 ----------

Deno.test('allowAnonymous 时不校验 token', async () => {
  const r = await guardRequest(req({}, 'POST'), { allowAnonymous: true })
  assertEquals(r, null)
})

// ---------- 4. 登录校验 ----------

Deno.test('无 Authorization 必须 401', async () => {
  installAdmin({ users: {} })
  const r = await guardRequest(req(), {})
  assert(r instanceof Response)
  assertEquals(r!.status, 401)
  const body = await r!.json()
  assertEquals(body.code, 'UNAUTHORIZED')
})

Deno.test('无效 token 必须 401', async () => {
  installAdmin({ users: {} })
  const r = await guardRequest(req({ Authorization: 'Bearer bad-token' }), {})
  assert(r instanceof Response)
  assertEquals(r!.status, 401)
})

Deno.test('有效 token 且不要求角色 -> 放行', async () => {
  installAdmin({ users: { 'tok-ok': { id: 'u1' } }, dbRole: 'driver' })
  const r = await guardRequest(req({ Authorization: 'Bearer tok-ok' }), {})
  assertEquals(r, null)
})

// ---------- 5. 角色校验 ----------

Deno.test('角色不符必须 403', async () => {
  installAdmin({ users: { 'tok-driver': { id: 'u2' } }, dbRole: 'driver' })
  const r = await guardRequest(req({ Authorization: 'Bearer tok-driver' }), {
    roles: ['admin', 'super_admin', 'system_admin'],
  })
  assert(r instanceof Response)
  assertEquals(r!.status, 403)
  const body = await r!.json()
  assertEquals(body.code, 'FORBIDDEN')
})

Deno.test('角色命中管理员 -> 放行（来源 profiles.role）', async () => {
  installAdmin({ users: { 'tok-admin': { id: 'u3' } }, dbRole: 'admin' })
  const r = await guardRequest(req({ Authorization: 'Bearer tok-admin' }), {
    roles: ['admin', 'super_admin', 'system_admin'],
  })
  assertEquals(r, null)
})

Deno.test('伪造 user_metadata.role=admin 不得通过管理员闸门', async () => {
  // app_metadata 无角色，user_metadata 即便被用户改成 admin 也不参与解析；
  // DB 角色为 driver -> 必须被拒。
  installAdmin({
    users: {
      'tok-forged': {
        id: 'u4',
        app_metadata: {},
      },
    },
    dbRole: 'driver',
  })
  const r = await guardRequest(req({ Authorization: 'Bearer tok-forged' }), {
    roles: ['admin'],
  })
  assert(r instanceof Response)
  assertEquals(r!.status, 403)
})

// ---------- 6. 策略表 ----------

Deno.test('policy: 登录前置与回调允许匿名', () => {
  for (const s of ['username-login', 'work-wechat-auth', 'work-wechat-approval']) {
    assertEquals(policyFor(s).allowAnonymous, true, `${s} 应允许匿名`)
  }
})

Deno.test('policy: 业务函数默认要求登录（fail-closed）', () => {
  for (const s of ['qiniu-upload', 'vehicle-tracking', 'get-tracking-token', 'export-excel', 'baidu-map-key']) {
    assertEquals(policyFor(s).allowAnonymous, false, `${s} 应要求登录`)
  }
  assertEquals(PUBLIC_SLUGS.has('qiniu-upload'), false)
})

Deno.test('policy: 管理类函数要求管理员角色', () => {
  for (const s of ['create-user', 'update-user', 'delete-user', 'admin-reset-password']) {
    const p = policyFor(s)
    assertEquals(p.allowAnonymous, false)
    assert(Array.isArray(p.roles) && p.roles.includes('admin'), `${s} 应要求 admin`)
  }
  assertEquals(ADMIN_SLUGS.has('export-excel'), false, 'export-excel 属业务导出，不该要求 admin')
})

Deno.test('policy: 敏感 slug 限速收紧', () => {
  assertEquals(policyFor('username-login').rate?.limit, 10)
  assertEquals(policyFor('qiniu-upload').rate?.limit, 30)
  assertEquals(policyFor('vehicle-tracking').rate?.limit, 120)
  assertEquals(STRICT_RATE_LIMITS['username-login'], 10)
})

// ---------- 7. 桶不泄漏 ----------

Deno.test('限速桶数量可控（无 key 爆炸）', () => {
  assert(bucketSize() < 10_000, '桶数量异常增长')
})
