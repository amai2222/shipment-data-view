/**
 * 让旧页面在部署后依然能加载旧 chunk。
 *
 * 问题：Cloudflare Pages 每次部署只保留当前构建的 assets。
 * 用户停在旧页面时点菜单，请求的是旧 hash 的 chunk（已被删除）→ 404 → 页面加载失败。
 *
 * 做法：构建完成后，把线上上一版 asset-manifest.json 里列出的文件
 * 从当前线上补回 dist/assets。这样新旧两套 chunk 同时存在，
 * 旧页面无需刷新也能正常工作。
 *
 * 只保留「上一版」，不做无限累积，dist 体积可控。
 *
 * 2026-12-14 全本地化补充：补回前做内容体检。
 * 线上上一版若还是「云端时期」的构建，chunk 内联了云端 anon JWT 和
 * *.supabase.co 地址，补回来等于把云端硬编码又搬进新产物。
 * 这类文件一律丢弃（purged），并计数打印。判定规则见 isTainted()。
 */

import fs from 'node:fs';
import path from 'node:path';
import https from 'node:https';

const DIST = path.resolve(process.env.DIST_DIR || 'dist');
const ASSETS = path.join(DIST, 'assets');
const ORIGIN = (process.env.CARRY_OVER_ORIGIN || 'https://ynzkzy.325218.xyz').replace(/\/+$/, '');
const MANIFEST = 'asset-manifest.json';

// 云端残留特征：命任一条即视为不可补回
const TAINT_PATTERNS = [
  'mnwzvtvyauyxwowjjsmf', // 云端 Supabase 项目 ref（已暂停）
  '.supabase.co', // 云端 Supabase 主机
  '47.102.24.92:9025', // 旧备用入口硬编码 IP
];

// 注意：大多数 chunk 里的云端 ref 是 base64 藏在 anon JWT payload 里，
// 明文字符串匹配不到（2026-12-14 实测：只抓到 4 个同时含明文的文件，漏了 40+）。
// 因此必须解码 JWT 比对 ref。
const JWT_RE = /eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/g;
const LOCAL_REF = 'zkzylocal';

function jwtRef(token) {
  try {
    const payload = token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/');
    const json = JSON.parse(Buffer.from(payload, 'base64').toString('utf8'));
    return json.ref || null;
  } catch {
    return null;
  }
}

function isTainted(filePath) {
  let text;
  try {
    text = fs.readFileSync(filePath, 'utf8');
  } catch {
    return null;
  }

  const literal = TAINT_PATTERNS.find((p) => text.includes(p));
  if (literal) return literal;

  for (const token of text.match(JWT_RE) || []) {
    const ref = jwtRef(token);
    if (ref && ref !== LOCAL_REF) return `anon-ref:${ref}`;
  }

  return null;
}

function listAssets() {
  if (!fs.existsSync(ASSETS)) return [];
  return fs
    .readdirSync(ASSETS)
    .filter((f) => !f.startsWith('.') && fs.statSync(path.join(ASSETS, f)).isFile());
}

function fetchJson(url) {
  return new Promise((resolve) => {
    const req = https.get(url, { timeout: 15000 }, (res) => {
      if (res.statusCode !== 200) {
        res.resume();
        return resolve(null);
      }
      let data = '';
      res.setEncoding('utf8');
      res.on('data', (c) => (data += c));
      res.on('end', () => {
        try {
          resolve(JSON.parse(data));
        } catch {
          resolve(null);
        }
      });
    });
    req.on('error', () => resolve(null));
    req.on('timeout', () => {
      req.destroy();
      resolve(null);
    });
  });
}

function download(url, dest) {
  return new Promise((resolve) => {
    const req = https.get(url, { timeout: 25000 }, (res) => {
      if (res.statusCode !== 200) {
        res.resume();
        return resolve(false);
      }
      const out = fs.createWriteStream(dest);
      res.pipe(out);
      out.on('finish', () => out.close(() => resolve(true)));
      out.on('error', () => resolve(false));
    });
    req.on('error', () => resolve(false));
    req.on('timeout', () => {
      req.destroy();
      resolve(false);
    });
  });
}

async function main() {
  if (!fs.existsSync(ASSETS)) {
    console.log('[carry-over] 未找到 dist/assets，跳过');
    return;
  }

  // 过渡期开关：本次发布若上一版整体是「云端时期」产物，补回只会把云端硬编码搬回来，
  // 用 CARRY_OVER=off 直接跳过（仅生成新清单）。
  if (String(process.env.CARRY_OVER || '').toLowerCase() === 'off') {
    const only = listAssets();
    fs.writeFileSync(
      path.join(DIST, MANIFEST),
      JSON.stringify({ generatedAt: new Date().toISOString(), count: only.length, assets: only }, null, 2),
    );
    console.log(`[carry-over] CARRY_OVER=off，跳过补回，本次产物共 ${only.length} 个`);
    return;
  }

  const before = new Set(listAssets());
  const online = await fetchJson(`${ORIGIN}/${MANIFEST}?_=${Date.now()}`);
  const previous = Array.isArray(online?.assets) ? online.assets : [];

  if (previous.length === 0) {
    console.log('[carry-over] 线上暂无 asset-manifest.json（首次启用），本次只生成清单');
  }

  let carried = 0;
  let failed = 0;
  let purged = 0;
  const purgedList = [];
  for (const file of previous) {
    // 只允许安全文件名，防路径穿越
    if (typeof file !== 'string' || !/^[A-Za-z0-9._-]+$/.test(file)) continue;
    if (before.has(file)) continue;

    const dest = path.join(ASSETS, file);
    const ok = await download(`${ORIGIN}/assets/${file}`, dest);
    if (!ok) {
      failed += 1;
      continue;
    }

    const taint = isTainted(dest);
    if (taint) {
      // 云端时期产物：保留它等于把云端硬编码搬进新包，直接丢弃
      try {
        fs.rmSync(dest, { force: true });
      } catch {
        /* 忽略删除失败，后面的 verify-no-cloud-refs 会兜住 */
      }
      purged += 1;
      purgedList.push(`${file} (${taint})`);
      continue;
    }

    carried += 1;
  }

  const all = listAssets();
  fs.writeFileSync(
    path.join(DIST, MANIFEST),
    JSON.stringify({ generatedAt: new Date().toISOString(), count: all.length, assets: all }, null, 2),
  );

  console.log(
    `[carry-over] 上一版 ${previous.length} 个，补回 ${carried} 个，丢弃云端残留 ${purged} 个，失败 ${failed} 个，本次产物共 ${all.length} 个`,
  );
  if (purgedList.length) {
    console.log(`[carry-over] 已丢弃：${purgedList.join(', ')}`);
  }
}

main().catch((err) => {
  // 补回失败不应阻断部署
  console.warn('[carry-over] 执行异常，已忽略:', err?.message || err);
});
