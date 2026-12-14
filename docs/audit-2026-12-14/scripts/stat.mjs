import fs from 'fs'; import path from 'path';
function walk(d, out=[]) { for (const e of fs.readdirSync(d,{withFileTypes:true})) { const p=path.join(d,e.name); if (e.isDirectory()) walk(p,out); else out.push(p);} return out;}
const files = walk('src').filter(f=>/\.(ts|tsx)$/.test(f));
let total=0; const rows=[];
for (const f of files){ const t=fs.readFileSync(f,'utf8'); const n=t.split('\n').length; total+=n; rows.push([n,f,t.length,t.split('\n').filter(l=>/^\s*\/\//.test(l)).length]); }
console.log('files', files.length, 'lines', total);
rows.sort((a,b)=>b[0]-a[0]);
console.log('--- TOP 25 ---'); rows.slice(0,25).forEach(r=>console.log(String(r[0]).padStart(6), r[1]));
const sql = walk('supabase/migrations').filter(f=>f.endsWith('.sql'));
let sq=0; for(const f of sql) sq += fs.readFileSync(f,'utf8').split('\n').length;
console.log('--- SQL migrations:', sql.length, 'lines', sq);
// 大文件阈值统计
const buckets = { '>2000行':0,'1000-2000':0,'500-1000':0,'200-500':0,'<200':0 };
for(const r of rows){ if(r[0]>2000)buckets['>2000行']++; else if(r[0]>1000)buckets['1000-2000']++; else if(r[0]>500)buckets['500-1000']++; else if(r[0]>200)buckets['200-500']++; else buckets['<200']++; }
console.log(JSON.stringify(buckets));
