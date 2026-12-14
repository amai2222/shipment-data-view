import fs from 'fs'; import path from 'path';
const dir='supabase/migrations';
const files=fs.readdirSync(dir).filter(f=>f.endsWith('.sql')).sort();
const defs={}; // name -> [{file,line}]
for(const f of files){ const t=fs.readFileSync(path.join(dir,f),'utf8').split('\n');
  t.forEach((l,i)=>{ const m=l.match(/create\s+(or\s+replace\s+)?function\s+(?:public\.)?"?([a-z0-9_]+)"?\s*\(/i); if(m){ const n=m[2].toLowerCase(); (defs[n]=defs[n]||[]).push({file:f,line:i+1}); } });
}
const dups=Object.entries(defs).filter(([n,v])=>v.length>1).sort((a,b)=>b[1].length-a[1].length);
console.log('函数总数', Object.keys(defs).length, '重复定义数', dups.length);
console.log('--- TOP 15 ---');
dups.slice(0,15).forEach(([n,v])=>console.log(v.length, n, '最后:', v[v.length-1].file+':'+v[v.length-1].line));
fs.writeFileSync('/tmp/rpc-defs.json', JSON.stringify(defs));
// 前端 rpc 调用
function walk(d,o=[]){for(const e of fs.readdirSync(d,{withFileTypes:true})){const p=path.join(d,e.name); if(e.isDirectory())walk(p,o); else o.push(p);} return o;}
const src=walk('src').filter(f=>/\.(ts|tsx)$/.test(f));
const calls={};
for(const f of src){ const t=fs.readFileSync(f,'utf8'); const re=/\.rpc\(\s*['"`]([a-zA-Z0-9_]+)['"`]/g; let m; while((m=re.exec(t))){ (calls[m[1]]=calls[m[1]]||new Set()).add(f); } }
const callNames=Object.keys(calls);
console.log('前端调用 RPC 名数', callNames.length);
const missing=callNames.filter(n=>!defs[n.toLowerCase()]);
console.log('--- 前端调用但 migration 无定义 ('+missing.length+') ---'); missing.slice(0,40).forEach(n=>console.log(' ',n,'@',[...calls[n]][0]));
fs.writeFileSync('/tmp/rpc-calls.json', JSON.stringify(Object.fromEntries(Object.entries(calls).map(([k,v])=>[k,[...v]]))));
