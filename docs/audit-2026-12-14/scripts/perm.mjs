import fs from 'fs'; import path from 'path';
const dir='supabase/migrations';
const files=fs.readdirSync(dir).filter(f=>f.endsWith('.sql')).sort();
// 建 函数名 -> 最后定义位置
const last={};
for(const f of files){ const t=fs.readFileSync(path.join(dir,f),'utf8'); const lines=t.split('\n');
  lines.forEach((l,i)=>{ const m=l.match(/create\s+(?:or\s+replace\s+)?function\s+(?:public\.)?"?([a-z0-9_]+)"?\s*\(/i); if(m) last[m[1].toLowerCase()]={file:f,line:i+1}; });
}
// 提取每个函数的函数体（从定义行到下一个 create function 或文件末尾，粗略 400 行窗口）
function bodyOf(name){ const {file,line}=last[name]; const t=fs.readFileSync(path.join(dir,file),'utf8');
  const idx=t.split('\n'); let out=[]; for(let i=line-1;i<Math.min(idx.length,line+400);i++){ if(i>line&&/^create\s+(or\s+replace\s+)?function/i.test(idx[i])) break; out.push(idx[i]); } return out.join('\n'); }
// 前端调用的 rpc
function walk(d,o=[]){for(const e of fs.readdirSync(d,{withFileTypes:true})){const p=path.join(d,e.name); if(e.isDirectory())walk(p,o); else o.push(p);} return o;}
const calls=new Set();
for(const f of walk('src').filter(f=>/\.(ts|tsx)$/.test(f))){ const t=fs.readFileSync(f,'utf8'); for(const m of t.matchAll(/\.rpc\(\s*['"`]([a-zA-Z0-9_]+)['"`]/g)) calls.add(m[1]); }
let has=0,no=0,undef=0; const noList=[];
for(const c of calls){ const k=c.toLowerCase(); if(!last[k]){undef++;continue;}
  const b=bodyOf(k);
  if(/has_function_permission|is_admin\(|is_internal_user\(|auth\.uid\(\)|current_user|role/i.test(b)) has++;
  else { no++; noList.push(c+'  ['+last[k].file+':'+last[k].line+']'); }
}
console.log('前端调用 rpc', calls.size, '| 有校验', has, '| 无任何校验', no, '| migration 无定义', undef);
console.log('\n--- 无校验清单 ---'); noList.forEach(x=>console.log(' ',x));
