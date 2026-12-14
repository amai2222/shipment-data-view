#!/usr/bin/env node
/**
 * 补全 _shared/auth.ts 的 CORS 白名单。
 *
 * 背景：
 *   - 原白名单只有 ynzkzy / zkzy 两个精确域；
 *   - Cloudflare Pages 每次预览部署的域名形如 https://<hash>.shipment-data-view.pages.dev，
 *     无法穷举，必须按后缀放行；
 *   - 本地开发（vite dev server / 局域网直连）需要放行 http 私有网段。
 *
 * 一次性脚本，可重复执行（已打过则无操作）。
 */
'use strict'

const fs = require('fs')
const path = require('path')

const FILE = path.join(__dirname, '..', 'supabase', 'functions', '_shared', 'auth.ts')

if (!fs.existsSync(FILE)) {
  console.error('FATAL: 找不到 ' + FILE)
  process.exit(1)
}

const raw = fs.readFileSync(FILE, 'utf8')
const hadCRLF = raw.includes('\r\n')
// 归一化为 LF 便于精确替换，最后再还原
let src = raw.replace(/\r\n/g, '\n')

if (src.includes('DEFAULT_ALLOWED_ORIGIN_SUFFIXES')) {
  console.log('SKIP: 白名单补丁已存在，无需重复执行')
  process.exit(0)
}

/** 精确替换，断言命中次数必须为 1 */
function replaceOnce(label, needle, replacement) {
  const n = src.split(needle).length - 1
  if (n !== 1) {
    console.error(`FATAL: [${label}] 期望命中 1 次，实际 ${n} 次`)
    process.exit(1)
  }
  src = src.split(needle).join(replacement)
  console.log(`OK: [${label}]`)
}

// ── 1) 精确域列表 + 后缀规则 + 本地开发规则 ─────────────────────────────
replaceOnce(
  'origins-const',
  `const DEFAULT_ALLOWED_ORIGINS = [
  'https://ynzkzy.325218.xyz',
  'https://zkzy.325218.xyz',
]`,
  `const DEFAULT_ALLOWED_ORIGINS = [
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
  /^http:\\/\\/(?:localhost|127\\.0\\.0\\.1|0\\.0\\.0\\.0|10\\.\\d{1,3}\\.\\d{1,3}\\.\\d{1,3}|192\\.168\\.\\d{1,3}\\.\\d{1,3}|172\\.(?:1[6-9]|2\\d|3[01])\\.\\d{1,3}\\.\\d{1,3})(?::\\d{1,5})?$/`,
)

// ── 2) 读取与匹配逻辑 ─────────────────────────────────────────────────
replaceOnce(
  'getAllowedOrigins',
  `function getAllowedOrigins(): string[] {
  const raw = Deno.env.get('ALLOWED_ORIGINS') ?? ''
  const list = raw
    .split(',')
    .map((o) => o.trim())
    .filter(Boolean)
  return list.length > 0 ? list : DEFAULT_ALLOWED_ORIGINS
}`,
  `function parseList(raw: string | undefined): string[] {
  return (raw ?? '')
    .split(',')
    .map((o) => o.trim().replace(/\\/$/, ''))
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
  const o = origin.trim().replace(/\\/$/, '')
  if (!o) return false
  if (getAllowedOrigins().includes(o)) return true
  if (o.startsWith('https://')) {
    for (const s of getAllowedOriginSuffixes()) {
      if (o.endsWith(s)) return true
    }
  }
  if (devOriginsEnabled() && DEV_ORIGIN_RE.test(o)) return true
  return false
}`,
)

// ── 3) getCorsHeaders 改用统一判定 ────────────────────────────────────
replaceOnce(
  'getCorsHeaders-body',
  `  const origin = req?.headers.get('Origin') ?? ''
  if (origin && getAllowedOrigins().includes(origin)) {
    headers['Access-Control-Allow-Origin'] = origin
  }`,
  `  const origin = req?.headers.get('Origin') ?? ''
  // 仅在命中白名单时回显 Origin；非白名单不返回该头，浏览器侧直接拦截。
  // 注意：不回 Access-Control-Allow-Credentials —— 前端用 Bearer token，
  // 不需要跨域 cookie，开了反而扩大攻击面。
  if (isAllowedOrigin(origin)) {
    headers['Access-Control-Allow-Origin'] = origin
  }`,
)

// ── 4) 还原行尾并落盘 ────────────────────────────────────────────────
if (hadCRLF) src = src.replace(/\n/g, '\r\n')
fs.writeFileSync(FILE, src, 'utf8')

console.log('\nDONE: ' + FILE)
console.log('  原行尾 = ' + (hadCRLF ? 'CRLF' : 'LF') + '，已保持')
console.log('  新大小 = ' + fs.statSync(FILE).size + ' B')
