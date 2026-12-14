#!/usr/bin/env node
/**
 * 移除角色解析中对 user_metadata.role 的信任。
 *
 * 漏洞：Supabase 的 user_metadata 是登录用户可以自行写入的字段
 *   supabase.auth.updateUser({ data: { role: 'admin' } })
 * 而 requireUser 把 user_metadata.role 排在 user_roles / profiles 之前，
 * 等于任意登录用户可自封 admin。
 *
 * 现场证据（zkzylogistics，50 用户）：
 *   25 个用户 raw_user_meta_data 带 role；其中 2 个与 profiles.role 不一致：
 *     luyanjiang@test.com  meta=finance   db=admin
 *     yangye@test.com      meta=operator  db=admin
 *   app_metadata.role 全为 null，故「优先级第一」的分支形同虚设，实际一直吃 meta。
 *
 * 修复后信任链：app_metadata.role（仅 service_role 可写）-> user_roles -> profiles.role
 */
'use strict'

const fs = require('fs')
const path = require('path')

const ROOT = path.join(__dirname, '..')
const AUTH = path.join(ROOT, 'supabase', 'functions', '_shared', 'auth.ts')
const DEL = path.join(ROOT, 'supabase', 'functions', 'delete-user', 'index.ts')

let failed = false

function patchFile(file, edits) {
  if (!fs.existsSync(file)) {
    console.error('FATAL: 找不到 ' + file)
    failed = true
    return
  }
  const raw = fs.readFileSync(file, 'utf8')
  const hadCRLF = raw.includes('\r\n')
  let src = raw.replace(/\r\n/g, '\n')
  const rel = path.relative(ROOT, file)

  console.log('\n── ' + rel + ' ──')

  for (const e of edits) {
    if (src.includes(e.marker)) {
      console.log(`SKIP: ${e.label}（已打过）`)
      continue
    }
    const n = src.split(e.needle).length - 1
    if (n !== 1) {
      console.error(`FATAL: ${e.label} 期望命中 1 次，实际 ${n} 次`)
      failed = true
      return
    }
    src = src.split(e.needle).join(e.replacement)
    console.log(`OK: ${e.label}`)
  }

  if (hadCRLF) src = src.replace(/\n/g, '\r\n')
  fs.writeFileSync(file, src, 'utf8')
  console.log(`  行尾=${hadCRLF ? 'CRLF' : 'LF'} 大小=${fs.statSync(file).size} B`)
}

// ── auth.ts：requireUser 的角色解析 ────────────────────────────────────
patchFile(AUTH, [
  {
    label: 'requireUser-role-chain',
    marker: '绝不使用 user_metadata.role',
    needle: `  const role =
    (user.app_metadata?.role as string | undefined) ??
    (user.user_metadata?.role as string | undefined) ??
    (await roleFromUserRoles(adminClient, user.id)) ??
    (await roleFromProfiles(adminClient, user.id)) ??
    null

  return { ok: true, user, role }`,
    replacement: `  // 角色解析只信任服务端可控来源，按优先级：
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

  return { ok: true, user, role }`,
  },
  {
    label: 'requireRole-role-chain',
    marker: '不使用 user_metadata.role（用户可自写）',
    needle: `  const role =
    opts?.resolvedRole ??
    (user.app_metadata?.role as string | undefined) ??
    (user.user_metadata?.role as string | undefined) ??
    null`,
    replacement: `  // 不使用 user_metadata.role（用户可自写）。resolvedRole 由调用方传入，
  // 通常来自 requireUser 的 DB 查询结果，是首选来源。
  const role =
    opts?.resolvedRole ??
    (user.app_metadata?.role as string | undefined) ??
    null`,
  },
])

// ── delete-user：目标用户角色判定 ─────────────────────────────────────
patchFile(DEL, [
  {
    label: 'target-role-chain',
    marker: '会让纵向越权判定失真',
    needle: `    const targetRole =
      (targetAuthUser?.user?.app_metadata?.role as string | undefined) ??
      (targetAuthUser?.user?.user_metadata?.role as string | undefined) ??
      (targetUser.role as string | undefined) ??
      null`,
    replacement: `    // 目标角色只信服务端可控来源：app_metadata（仅 service_role 可写）优先，
    // 其次 profiles.role（targetUser 来自上面的 profiles 查询，select('*') 含 role）。
    // 不使用 user_metadata.role —— 用户可自行写入，会让纵向越权判定失真。
    const targetRole =
      (targetAuthUser?.user?.app_metadata?.role as string | undefined) ??
      (targetUser.role as string | undefined) ??
      null`,
  },
])

if (failed) {
  console.error('\n存在失败项，未全部应用。')
  process.exit(1)
}
console.log('\nDONE')
