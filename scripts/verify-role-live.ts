// 真实库角色解析诊断：验证 requireUser 的 DB 兜底链路在 zkzylogistics 上可用
// 运行：deno run -A --env-file=/opt/zkzy/edge-functions/.env scripts/verify-role-live.ts
import { createClient } from 'https://esm.sh/@supabase/supabase-js@2'

const url = Deno.env.get('SUPABASE_URL')
const key = Deno.env.get('SUPABASE_SERVICE_ROLE_KEY')
if (!url || !key) {
  console.error('缺少 SUPABASE_URL / SUPABASE_SERVICE_ROLE_KEY')
  Deno.exit(1)
}

const db = createClient(url, key)

type Row = { id: string; email: string | null; role: string | null }

// 现场 MISMATCH 样本 + 一个正常样本，验证修复后的解析结果
const targets = ['yangye@test.com', 'luyanjiang@test.com', 'heluna@test.com', 'puzhuo@test.com']

console.log('=== 角色解析链路（模拟 requireUser 修复后的顺序）===')
let bad = 0

for (const email of targets) {
  const { data: p, error: pe } = await db
    .from('profiles')
    .select('id, email, role')
    .eq('email', email)
    .maybeSingle<Row>()

  if (pe || !p) {
    console.log(`  ${email}  profiles 查询失败: ${pe?.message ?? '无记录'}`)
    bad++
    continue
  }

  // 对应 roleFromUserRoles
  const { data: ur, error: ue } = await db
    .from('user_roles')
    .select('role')
    .eq('user_id', p.id)
    .limit(1)
    .maybeSingle<{ role: string | null }>()

  const resolved = ur?.role ?? p.role ?? null
  const flag = typeof resolved === 'string' && resolved.length > 0 ? 'OK' : 'BAD'
  if (flag === 'BAD') bad++

  console.log(
    `  [${flag}] ${email.padEnd(24)} user_roles=${String(ur?.role ?? '(none)').padEnd(10)}` +
      ` profiles=${String(p.role).padEnd(14)} => resolved=${resolved}` +
      (ue ? ` (user_roles err: ${ue.message})` : ''),
  )
}

console.log('\n=== role 字段返回类型 ===')
const { data: sample } = await db.from('profiles').select('role').limit(3)
for (const r of sample ?? []) {
  console.log(`  typeof=${typeof r.role}  value=${JSON.stringify(r.role)}`)
}

console.log(`\n结果: ${bad === 0 ? 'ALL OK' : `${bad} 项异常`}`)
if (bad > 0) Deno.exit(1)
