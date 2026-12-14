import fs from 'fs';
const dir='supabase/migrations';
const files=fs.readdirSync(dir).filter(f=>f.endsWith('.sql'));
const tables=new Set(), rls=new Set(), grants=new Set();
for(const f of files){ const t=fs.readFileSync(dir+'/'+f,'utf8');
  for(const m of t.matchAll(/create\s+table\s+(?:if\s+not\s+exists\s+)?(?:public\.)?"?([a-z0-9_]+)"?/gi)) tables.add(m[1].toLowerCase());
  for(const m of t.matchAll(/alter\s+table\s+(?:only\s+)?(?:public\.)?"?([a-z0-9_]+)"?\s+enable\s+row\s+level\s+security/gi)) rls.add(m[1].toLowerCase());
  for(const m of t.matchAll(/grant\s+[^;]*?\s+on\s+(?:table\s+)?(?:public\.)?"?([a-z0-9_]+)"?\s+to\s+([a-z_,\s]+)/gi)) grants.add(m[1].toLowerCase()+' -> '+m[2].trim());
}
const noRls=[...tables].filter(t=>!rls.has(t)&&!t.startsWith('pg_'));
console.log('表数',tables.size,'开RLS',[...tables].filter(t=>rls.has(t)).length,'未开RLS',noRls.length);
console.log('未开RLS表:',noRls.join(', '));
const anonGrants=[...grants].filter(g=>/anon/.test(g));
console.log('\n显式 GRANT 给 anon 的条数:',anonGrants.length); anonGrants.slice(0,15).forEach(g=>console.log(' ',g));
