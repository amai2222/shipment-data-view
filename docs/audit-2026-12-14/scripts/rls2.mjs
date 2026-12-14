import fs from 'fs';
const dir='supabase/migrations'; const files=fs.readdirSync(dir).filter(f=>f.endsWith('.sql'));
const tables=new Map(), rls=new Set();
for(const f of files){ const t=fs.readFileSync(dir+'/'+f,'utf8');
  const code=t.split('\n').filter(l=>!l.trim().startsWith('--')).join('\n');
  for(const m of code.matchAll(/create\s+table\s+(?:if\s+not\s+exists\s+)?(?:public\.)?"?([a-z_][a-z0-9_]*)"?\s*\(/gi)) tables.set(m[1].toLowerCase(), f);
  for(const m of code.matchAll(/alter\s+table\s+(?:only\s+)?(?:public\.)?"?([a-z_][a-z0-9_]*)"?\s+enable\s+row\s+level\s+security/gi)) rls.add(m[1].toLowerCase());
}
const noRls=[...tables.keys()].filter(t=>!rls.has(t));
console.log('真实建表', tables.size, '| 开RLS', [...tables.keys()].filter(t=>rls.has(t)).length, '| 未开', noRls.length);
noRls.forEach(t=>console.log(' ', t, '(', tables.get(t), ')'));
