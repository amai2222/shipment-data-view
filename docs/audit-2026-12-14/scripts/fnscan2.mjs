import fs from 'fs';
const dir='supabase/functions';
const fns=fs.readdirSync(dir).filter(d=>fs.statSync(dir+'/'+d).isDirectory()&&!d.startsWith('_'));
const rows=[];
for(const d of fns){ const f=`${dir}/${d}/index.ts`; if(!fs.existsSync(f)){rows.push([d,'NO_INDEX']);continue;}
  const t=fs.readFileSync(f,'utf8');
  const readHdr=/headers\.get\(\s*['"`][Aa]uthorization/.test(t) || /req\.headers\[['"`]authorization/.test(t);
  const getUser=/auth\.getUser\(|\.getUser\(/.test(t);
  const verify=/admin\.auth\.getUser|jwtVerify|verifyJWT/.test(t);
  const perm=/has_function_permission/.test(t);
  const roleChk=/user_roles|profiles.*role|\[\s*['"]admin['"]/.test(t);
  rows.push([d, readHdr||getUser||verify ? 'AUTH' : 'NO_AUTH', perm?'PERM':'', roleChk?'ROLE':'', t.split('\n').length]);
}
const noauth=rows.filter(r=>r[1]==='NO_AUTH');
console.log('总数',rows.length,'真正无鉴权',noauth.length);
noauth.forEach(r=>console.log(' ',r[0],'行数',r[4]));
console.log('\n带 has_function_permission 的函数:', rows.filter(r=>r[2]).map(r=>r[0]).join(', ')||'无');
console.log('带角色判断的:', rows.filter(r=>r[3]).map(r=>r[0]).join(', ')||'无');
