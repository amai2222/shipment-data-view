import fs from 'fs';
const pages=['PaymentAudit','InvoiceAudit','PaymentRequestsList','PaymentInvoice','PaymentRequest','InvoiceRequestManagement'];
const norm=s=>s.replace(/\r/g,'');
const data={};
for(const p of pages){ const t=norm(fs.readFileSync(`src/pages/${p}.tsx`,'utf8'));
  data[p]={lines:t.split('\n').length, chars:t.length, fns:new Set([...t.matchAll(/const\s+([A-Za-z0-9_]{4,})\s*=/g)].map(m=>m[1])), imports:new Set([...t.matchAll(/from\s+['"]([^'"]+)['"]/g)].map(m=>m[1]))};
}
console.log('页面|行数|字符|const数|import数');
for(const p of pages) console.log([p,data[p].lines,data[p].chars,data[p].fns.size,data[p].imports.size].join('|'));
// 两两 Jaccard（函数名）
console.log('\n--- 函数名 Jaccard 相似度 ---');
for(let i=0;i<pages.length;i++)for(let j=i+1;j<pages.length;j++){
  const a=data[pages[i]].fns,b=data[pages[j]].fns; const inter=[...a].filter(x=>b.has(x)).length; const uni=new Set([...a,...b]).size;
  const r=inter/uni; if(r>0.3) console.log(pages[i],'vs',pages[j],(r*100).toFixed(1)+'%','共同函数',inter);
}
