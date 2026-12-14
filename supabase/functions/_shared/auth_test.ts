// 白名单判定单元测试（部署前本地验证）
// 运行：deno test --allow-env supabase/functions/_shared/auth_test.ts
import { assertEquals } from 'https://deno.land/std@0.224.0/assert/mod.ts'
import { isAllowedOrigin, requireUser } from './auth.ts'

const ALLOW = [
  'https://zkzy.325218.xyz',
  'https://ynzkzy.325218.xyz',
  'https://shipment-data-view.pages.dev',
  // Cloudflare Pages 预览部署（hash 前缀）
  'https://a1b2c3d4.shipment-data-view.pages.dev',
  'https://621948d4.shipment-data-view.pages.dev',
  // 本地开发
  'http://localhost:5173',
  'http://127.0.0.1:5173',
  'http://localhost:4173',
  'http://192.168.1.20:5173',
  'http://10.0.0.239:5173',
  'http://172.20.0.5:5173',
]

const DENY = [
  '',
  'null',
  'https://evil.com',
  'https://zkzy.325218.xyz.evil.com',
  'https://evil-zkzy.325218.xyz',
  // 后缀规则必须 https，http 不得放行
  'http://a1b2c3d4.shipment-data-view.pages.dev',
  // 同上：`-` 结尾不是 `.`，不属于本项目子域
  'https://evil-shipment-data-view.pages.dev',
  'https://shipment-data-view.pages.dev.evil.com',
  // https 本地不放行（只有 http 开发源）
  'https://localhost:5173',
  // 公网 http 不放行
  'http://example.com',
  // 带路径的异常形态（Origin 不应含路径）
  'https://evil.com/zkzy.325218.xyz',
]

Deno.test('白名单内 Origin 必须放行', () => {
  for (const o of ALLOW) {
    assertEquals(isAllowedOrigin(o), true, `应放行但被拒: ${o}`)
  }
})

Deno.test('非白名单 Origin 必须拒绝', () => {
  for (const o of DENY) {
    assertEquals(isAllowedOrigin(o), false, `应拒绝但放行: ${o}`)
  }
})

Deno.test('末尾斜杠不影响判定', () => {
  assertEquals(isAllowedOrigin('https://zkzy.325218.xyz/'), true)
})

Deno.test('null / undefined 安全拒绝', () => {
  assertEquals(isAllowedOrigin(null), false)
  assertEquals(isAllowedOrigin(undefined), false)
})

Deno.test('ALLOW_DEV_ORIGINS=false 时本地域不再放行', () => {
  Deno.env.set('ALLOW_DEV_ORIGINS', 'false')
  try {
    assertEquals(isAllowedOrigin('http://localhost:5173'), false)
    // 生产域不受影响
    assertEquals(isAllowedOrigin('https://zkzy.325218.xyz'), true)
  } finally {
    Deno.env.delete('ALLOW_DEV_ORIGINS')
  }
})

Deno.test('ALLOWED_ORIGINS 环境变量可覆盖默认精确列表', () => {
  Deno.env.set('ALLOWED_ORIGINS', 'https://custom.example.com')
  try {
    assertEquals(isAllowedOrigin('https://custom.example.com'), true)
    assertEquals(isAllowedOrigin('https://zkzy.325218.xyz'), false)
  } finally {
    Deno.env.delete('ALLOWED_ORIGINS')
  }
})

// ── 角色解析：不得信任 user_metadata.role ─────────────────────────────────

/** 构造链式查询桩，同时支持 .eq().limit().maybeSingle() 与 .eq().maybeSingle() */
function queryStub(data: unknown) {
  const p = Promise.resolve({ data, error: null })
  const node: Record<string, unknown> = {}
  node.select = () => node
  node.eq = () => node
  node.limit = () => node
  node.maybeSingle = () => p
  return node
}

function clientStub(opts: {
  metaRole?: string | null
  appRole?: string | null
  userRoles?: unknown
  profile?: unknown
}) {
  const user: Record<string, unknown> = { id: 'u-1', email: 'u1@test.com' }
  if (opts.metaRole) user.user_metadata = { role: opts.metaRole }
  if (opts.appRole) user.app_metadata = { role: opts.appRole }

  return {
    auth: {
      getUser: async (_t: string) => ({ data: { user }, error: null }),
    },
    from: (table: string) =>
      table === 'user_roles' ? queryStub(opts.userRoles ?? null) : queryStub(opts.profile ?? null),
  }
}

const fakeReq = () =>
  new Request('http://localhost/x', { headers: { Authorization: 'Bearer faketoken' } })

Deno.test('伪造 user_metadata.role=admin 不得提权，须以 DB 角色为准', async () => {
  const client = clientStub({
    metaRole: 'admin', // 用户可自行写入的伪造值
    userRoles: null, // user_roles 无记录
    profile: { role: 'driver' }, // DB 真实角色
  })
  const r = await requireUser(fakeReq(), client as never)
  assertEquals(r.ok, true)
  if (r.ok) {
    assertEquals(r.role, 'driver', 'user_metadata.role 竟然覆盖了 DB 角色')
  }
})

Deno.test('DB 为 admin 而 meta 被改成更低角色时，恢复为 admin', async () => {
  // 对应现场样本：yangye / luyanjiang 在 profiles 里是 admin，meta 里是 operator / finance
  const client = clientStub({
    metaRole: 'operator',
    userRoles: null,
    profile: { role: 'admin' },
  })
  const r = await requireUser(fakeReq(), client as never)
  assertEquals(r.ok, true)
  if (r.ok) assertEquals(r.role, 'admin')
})

Deno.test('app_metadata.role 作为服务端可控来源仍然优先', async () => {
  const client = clientStub({
    appRole: 'finance',
    metaRole: 'admin', // 伪造值，必须被忽略
    userRoles: null,
    profile: { role: 'driver' },
  })
  const r = await requireUser(fakeReq(), client as never)
  assertEquals(r.ok, true)
  if (r.ok) assertEquals(r.role, 'finance')
})

Deno.test('user_roles 优先于 profiles', async () => {
  const client = clientStub({
    userRoles: { role: 'admin' },
    profile: { role: 'viewer' },
  })
  const r = await requireUser(fakeReq(), client as never)
  assertEquals(r.ok, true)
  if (r.ok) assertEquals(r.role, 'admin')
})

Deno.test('无任何角色来源时返回 null，由 requireRole 拒绝', async () => {
  const client = clientStub({ metaRole: 'admin', userRoles: null, profile: null })
  const r = await requireUser(fakeReq(), client as never)
  assertEquals(r.ok, true)
  if (r.ok) assertEquals(r.role, null, '无 DB 角色时不得从 meta 兜底')
})

Deno.test('缺少 Authorization 头必须 401', async () => {
  const client = clientStub({ profile: { role: 'admin' } })
  const r = await requireUser(new Request('http://localhost/x'), client as never)
  assertEquals(r.ok, false)
  if (!r.ok) assertEquals(r.res.status, 401)
})
