// 共享鉴权工具 - Edge Functions 统一入口闸
// 提供：CORS 白名单、JWT 用户校验、角色校验、企业微信回调签名校验
// 注意：不 import @supabase/supabase-js 的类型。各函数锁定的版本不同（@2 与 @2.50.5），
// 跨版本套用 SupabaseClient 泛型会因私有成员差异导致 TS2345，故这里用最小结构类型。

/** 仅声明本模块实际用到的用户字段 */
export interface AuthUserLike {
  id: string
  email?: string | null
  app_metadata?: Record<string, any>
  user_metadata?: Record<string, any>
}

/** 仅声明本模块实际用到的 Supabase 客户端能力 */
export interface AuthClientLike {
  auth: {
    getUser(token: string): Promise<{ data: { user: AuthUserLike | null }; error: unknown }>
  }
  from(table: string): any
}

/** 统一错误码，便于前端识别并跳转登录/提示无权 */
export type AuthErrorCode = 'UNAUTHORIZED' | 'FORBIDDEN' | 'BAD_SIGNATURE'

const DEFAULT_ALLOWED_ORIGINS = [
  'https://ynzkzy.325218.xyz',
  'https://zkzy.325218.xyz',
  // Cloudflare Pages 生产域：与 zkzy / ynzkzy 指向同一份部署产物
  'https://shipment-data-view.pages.dev',
]

/**
 * 后缀规则：命中则视为白名单。
 * Cloudflare Pages 的每次预览部署域名形如
 * https://<hash>.shipment-data-view.pages.dev，无法穷举，故按后缀放行。
 */
const DEFAULT_ALLOWED_ORIGIN_SUFFIXES = [
  '.shipment-data-view.pages.dev',
]

/**
 * 本地 / 内网开发地址：仅允许 http 协议 + 回环或私有网段，端口可选。
 * 生产可用 ALLOW_DEV_ORIGINS=false 关闭（关闭后本地开发需自己配 ALLOWED_ORIGINS）。
 */
const DEV_ORIGIN_RE =
  /^http:\/\/(?:localhost|127\.0\.0\.1|0\.0\.0\.0|10\.\d{1,3}\.\d{1,3}\.\d{1,3}|192\.168\.\d{1,3}\.\d{1,3}|172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3})(?::\d{1,5})?$/

/** 角色权重：数值越大权限越高，用于「不能删除/操作比自己权限高的人」 */
const ROLE_WEIGHTS: Record<string, number> = {
  super_admin: 120,
  system_admin: 110,
  admin: 100,
  business: 60,
  finance: 60,
  operator: 50,
  partner: 40,
  fleet_manager: 40,
  viewer: 10,
  driver: 5,
}

/**
 * 读取允许的 Origin 白名单（环境变量 ALLOWED_ORIGINS，逗号分隔）
 */
function parseList(raw: string | undefined): string[] {
  return (raw ?? '')
    .split(',')
    .map((o) => o.trim().replace(/\/$/, ''))
    .filter(Boolean)
}

function getAllowedOrigins(): string[] {
  const list = parseList(Deno.env.get('ALLOWED_ORIGINS'))
  return list.length > 0 ? list : DEFAULT_ALLOWED_ORIGINS
}

function getAllowedOriginSuffixes(): string[] {
  const list = parseList(Deno.env.get('ALLOWED_ORIGIN_SUFFIXES'))
  return list.length > 0 ? list : DEFAULT_ALLOWED_ORIGIN_SUFFIXES
}

/** 本地开发域是否放行（默认放行，可用 ALLOW_DEV_ORIGINS=false 关闭） */
function devOriginsEnabled(): boolean {
  return (Deno.env.get('ALLOW_DEV_ORIGINS') ?? 'true').toLowerCase() !== 'false'
}

/**
 * 判断 Origin 是否属于白名单。
 * 规则优先级：精确域 -> https 后缀域 -> 本地/内网 http 域。
 * 后缀匹配强制要求 https，避免 http://evil-shipment-data-view.pages.dev 之类绕过。
 */
export function isAllowedOrigin(origin: string | null | undefined): boolean {
  if (!origin) return false
  const o = origin.trim().replace(/\/$/, '')
  if (!o) return false
  if (getAllowedOrigins().includes(o)) return true
  if (o.startsWith('https://')) {
    for (const s of getAllowedOriginSuffixes()) {
      if (o.endsWith(s)) return true
    }
  }
  if (devOriginsEnabled() && DEV_ORIGIN_RE.test(o)) return true
  return false
}

/**
 * 生成 CORS 响应头。仅当请求 Origin 命中白名单时才回 Access-Control-Allow-Origin，
 * 非白名单不返回该头（浏览器侧即被拦截），不使用通配符 '*'。
 */
export function getCorsHeaders(req: Request | null): Record<string, string> {
  const headers: Record<string, string> = {
    'Access-Control-Allow-Headers': 'authorization, x-client-info, apikey, content-type',
    'Access-Control-Allow-Methods': 'POST, GET, OPTIONS, PUT, DELETE',
    'Access-Control-Max-Age': '86400',
    Vary: 'Origin',
  }

  const origin = req?.headers.get('Origin') ?? ''
  // 仅在命中白名单时回显 Origin；非白名单不返回该头，浏览器侧直接拦截。
  // 注意：不回 Access-Control-Allow-Credentials —— 前端用 Bearer token，
  // 不需要跨域 cookie，开了反而扩大攻击面。
  if (isAllowedOrigin(origin)) {
    headers['Access-Control-Allow-Origin'] = origin
  }

  return headers
}

/** 构造统一错误响应 */
function errorResponse(
  status: number,
  code: AuthErrorCode,
  message: string,
  req?: Request | null,
): Response {
  return new Response(JSON.stringify({ error: message, code }), {
    status,
    headers: { ...getCorsHeaders(req ?? null), 'Content-Type': 'application/json' },
  })
}

export function unauthorized(message = '用户未认证，请重新登录', req?: Request | null): Response {
  return errorResponse(401, 'UNAUTHORIZED', message, req)
}

export function forbidden(message = '您没有权限执行该操作', req?: Request | null): Response {
  return errorResponse(403, 'FORBIDDEN', message, req)
}

export function badSignature(message = '签名校验失败', req?: Request | null): Response {
  return errorResponse(403, 'BAD_SIGNATURE', message, req)
}

export type GuardResult =
  | { ok: true; user: AuthUserLike; role: string | null }
  | { ok: false; res: Response }

/** 从 Authorization 头取出 Bearer token */
function extractBearerToken(req: Request): string | null {
  const auth = req.headers.get('Authorization') ?? req.headers.get('authorization') ?? ''
  const match = /^Bearer\s+(.+)$/i.exec(auth.trim())
  return match ? match[1].trim() : null
}

/** 查 user_roles 表（表不存在则忽略），取第一个角色 */
async function roleFromUserRoles(adminClient: AuthClientLike, userId: string): Promise<string | null> {
  try {
    const { data, error } = await adminClient
      .from('user_roles')
      .select('role')
      .eq('user_id', userId)
      .limit(1)
      .maybeSingle()

    if (error) return null
    return (data?.role as string | undefined) ?? null
  } catch {
    return null
  }
}

/** 查 profiles.role（本项目角色的真实来源），表不存在则忽略 */
async function roleFromProfiles(adminClient: AuthClientLike, userId: string): Promise<string | null> {
  try {
    const { data, error } = await adminClient
      .from('profiles')
      .select('role')
      .eq('id', userId)
      .maybeSingle()

    if (error) return null
    return (data?.role as string | undefined) ?? null
  } catch {
    return null
  }
}

/**
 * 校验请求携带的 JWT，并解析出角色。
 * 角色优先级：app_metadata.role > user_metadata.role > user_roles 表 > profiles.role
 */
export async function requireUser(
  req: Request,
  adminClient: AuthClientLike,
): Promise<GuardResult> {
  const token = extractBearerToken(req)
  if (!token) {
    return { ok: false, res: unauthorized('缺少 Authorization Bearer 令牌', req) }
  }

  const { data, error } = await adminClient.auth.getUser(token)
  if (error || !data?.user) {
    return { ok: false, res: unauthorized('登录状态无效或已过期，请重新登录', req) }
  }

  const user = data.user
  // 角色解析只信任服务端可控来源，按优先级：
  //   1) app_metadata.role —— 仅 service_role 可写
  //   2) user_roles 表
  //   3) profiles.role 表
  // 绝不使用 user_metadata.role：该字段登录用户可自行写入
  // （supabase.auth.updateUser({ data: { role: 'admin' } })），是直接的提权通道。
  const role =
    (user.app_metadata?.role as string | undefined) ??
    (await roleFromUserRoles(adminClient, user.id)) ??
    (await roleFromProfiles(adminClient, user.id)) ??
    null

  return { ok: true, user, role }
}

/**
 * 校验角色是否在允许列表内。
 * resolvedRole 为 requireUser 已解析出的角色（含表查询结果），不传则只读 JWT 内的 role 声明。
 */
export function requireRole(
  user: AuthUserLike,
  allowed: string[],
  opts?: { resolvedRole?: string | null; req?: Request | null },
): { ok: true } | { ok: false; res: Response } {
  // 不使用 user_metadata.role（用户可自写）。resolvedRole 由调用方传入，
  // 通常来自 requireUser 的 DB 查询结果，是首选来源。
  const role =
    opts?.resolvedRole ??
    (user.app_metadata?.role as string | undefined) ??
    null

  if (!role || !allowed.includes(role)) {
    return {
      ok: false,
      res: forbidden(`当前角色 ${role ?? '未知'} 无权执行该操作`, opts?.req ?? null),
    }
  }

  return { ok: true }
}

/** 角色权重（未知角色按 0 处理，避免越权） */
export function roleWeight(role: string | null | undefined): number {
  if (!role) return 0
  return ROLE_WEIGHTS[role] ?? 0
}

// ==================== 企业微信回调签名校验 ====================

export interface WecomCallbackParams {
  signature?: string | null
  msg_signature?: string | null
  timestamp?: string | null
  nonce?: string | null
  echostr?: string | null
  encrypt?: string | null
}

export interface WecomVerifyResult {
  ok: boolean
  reason?: string
  /** 密文模式下解密出的明文（XML/JSON 原文），明文模式为 undefined */
  plaintext?: string
}

/** SHA-1 十六进制摘要 */
export async function sha1Hex(input: string): Promise<string> {
  const buf = await crypto.subtle.digest('SHA-1', new TextEncoder().encode(input))
  return Array.from(new Uint8Array(buf))
    .map((b) => b.toString(16).padStart(2, '0'))
    .join('')
}

/** 企业微信签名：token/timestamp/nonce/payload 字典序排序后拼接再 sha1 */
export async function computeWecomSignature(
  token: string,
  timestamp: string,
  nonce: string,
  payload: string,
): Promise<string> {
  const sorted = [token, timestamp, nonce, payload].sort().join('')
  return await sha1Hex(sorted)
}

/** 定长比较，避免时序侧信道 */
function timingSafeEqual(a: string, b: string): boolean {
  if (a.length !== b.length) return false
  let diff = 0
  for (let i = 0; i < a.length; i++) {
    diff |= a.charCodeAt(i) ^ b.charCodeAt(i)
  }
  return diff === 0
}

/** 解码 base64 为字节数组；返回类型钉死 Uint8Array<ArrayBuffer>，满足 WebCrypto 的 BufferSource 要求 */
function base64ToBytes(b64: string): Uint8Array<ArrayBuffer> {
  const bin = atob(b64)
  const out = new Uint8Array(new ArrayBuffer(bin.length))
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i)
  return out
}

/**
 * 企业微信 AES 解密（密文模式用）。
 * 结构：16 字节随机串 + 4 字节网络序长度 + 明文 + receiveid
 * 注意：企微使用 32 字节块 padding，WebCrypto 自带的 PKCS#7 去填充不可用，
 * 因此这里解密后在密文尾部补一个 16 字节块再手动去填充。
 */
async function decryptWecomPayload(
  encryptB64: string,
  encodingAESKey: string,
  corpId?: string,
): Promise<string> {
  const keyBytes = base64ToBytes(`${encodingAESKey}=`)
  const key = await crypto.subtle.importKey('raw', keyBytes, 'AES-CBC', false, ['decrypt'])
  const iv = keyBytes.slice(0, 16)
  const cipher = base64ToBytes(encryptB64)

  // WebCrypto 会强制校验 PKCS#7（块大小 16），企微按 32 字节填充，
  // 先在尾部构造一个合法块，使其去填充后恰好得到原始密文
  const padLen = 16
  const padded = new Uint8Array(cipher.length + padLen)
  padded.set(cipher, 0)
  padded.fill(padLen, cipher.length)

  const plainBuf = await crypto.subtle.decrypt({ name: 'AES-CBC', iv }, key, padded)
  const plain = new Uint8Array(plainBuf)

  const msgLen = new DataView(plain.buffer, plain.byteOffset + 16, 4).getUint32(0)
  const msgBytes = plain.slice(20, 20 + msgLen)
  const receiveId = new TextDecoder().decode(plain.slice(20 + msgLen))

  if (corpId && receiveId && receiveId !== corpId) {
    throw new Error('receiveid 与企业 corpId 不匹配')
  }

  return new TextDecoder().decode(msgBytes)
}

/**
 * 校验企业微信回调签名。
 * - 密文模式：params.msg_signature 对 [token, timestamp, nonce, encrypt] 排序拼接后取 sha1
 * - 明文模式（后台 URL 校验）：params.signature 对 [token, timestamp, nonce, echostr] 取 sha1
 * 校验通过后若提供 encodingAESKey 且为密文，则顺带解出 plaintext。
 */
export async function verifyWecomSignature(
  params: WecomCallbackParams,
  token: string,
  encodingAESKey?: string,
  corpId?: string,
): Promise<WecomVerifyResult> {
  if (!token) return { ok: false, reason: 'missing_token' }

  const { timestamp, nonce } = params
  const signature = params.msg_signature || params.signature || ''
  const payload = params.encrypt ?? params.echostr ?? ''

  if (!signature || !timestamp || !nonce) {
    return { ok: false, reason: 'missing_signature_params' }
  }
  if (!payload) {
    return { ok: false, reason: 'missing_payload' }
  }

  const expected = await computeWecomSignature(token, timestamp, nonce, payload)
  if (!timingSafeEqual(expected.toLowerCase(), signature.toLowerCase())) {
    return { ok: false, reason: 'signature_mismatch' }
  }

  if (params.encrypt) {
    if (!encodingAESKey) return { ok: true, reason: 'no_aes_key' }
    try {
      const plaintext = await decryptWecomPayload(params.encrypt, encodingAESKey, corpId)
      return { ok: true, plaintext }
    } catch (e) {
      return { ok: false, reason: `decrypt_failed: ${e instanceof Error ? e.message : String(e)}` }
    }
  }

  // URL 校验的密文模式：echostr 本身即密文，签名对密文计算，需解密后再返回给企业微信
  if (params.echostr && encodingAESKey) {
    try {
      return { ok: true, plaintext: await decryptWecomPayload(params.echostr, encodingAESKey, corpId) }
    } catch {
      // 明文模式下 echostr 就是随机字符串，解密失败属正常，按明文回显
    }
  }

  return { ok: true }
}
