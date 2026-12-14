/**
 * 让旧页面在部署后依然能加载旧 chunk。
 *
 * 问题：Cloudflare Pages 每次部署只保留当前构建的 assets。
 * 用户停在旧页面时点菜单，请求的是旧 hash 的 chunk（已被删除）→ 404 → 页面加载失败。
 *
 * 做法：构建完成后，把线上上一版 assets-manifest.json 里列出的文件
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
import os from 'node:os';
import path from 'node:path';
import https from 'node:https';
import { ASSETS_MANIFEST_FILENAME } from './lib/manifest-path.mjs';

const DIST = path.resolve(process.env.DIST_DIR || 'dist');
const ASSETS = path.join(DIST, 'assets');
const ORIGIN = (process.env.CARRY_OVER_ORIGIN || 'https://ynzkzy.325218.xyz').replace(/\/+$/, '');
// 文件名必须与 verify-build.js 一致，统一从 lib/manifest-path.mjs 取，见该文件头注释。
const MANIFEST = ASSETS_MANIFEST_FILENAME;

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

/**
 * 抽查上一版产物是否属于「云端时期」。
 * 抽 8 个最可能内联 supabase client 的 chunk（main/partner/useVehicleTracking/VehicleTracking），
 * 下载到临时目录验内容，命中云端特征即判定整代产物不可补回。
 */
async function looksLikeCloudGeneration(previous, before) {
  const valid = previous.filter((f) => typeof f === 'string' && /^[A-Za-z0-9._-]+$/.test(f) && !before.has(f));
  if (valid.length === 0) return false;

  const priority = /^(main|partner|useVehicleTracking|VehicleTracking)-/;
  const picked = [
    ...valid.filter((f) => priority.test(f)).slice(0, 8),
    ...valid.filter((f) => !priority.test(f)).slice(0, 8),
  ].slice(0, 8);

  const tmp = fs.mkdtempSync(path.join(os.tmpdir(), 'carryprobe-'));
  let tainted = 0;
  try {
    for (const file of picked) {
      const dest = path.join(tmp, file);
      // eslint-disable-next-line no-await-in-loop
      const ok = await download(`${ORIGIN}/assets/${file}`, dest);
      if (!ok) continue;
      if (isTainted(dest)) tainted += 1;
    }
  } finally {
    try {
      fs.rmSync(tmp, { recursive: true, force: true });
    } catch {
      /* 临时目录清理失败不影响构建 */
    }
  }

  return tainted > 0;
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
    console.log(`[carry-over] 线上暂无 ${MANIFEST}（首次启用），本次只生成清单`);
  }

  // 自动判定「上一版是不是云端时期产物」：抽样下载几个 chunk 验内容。
  // 命中云端 anon / *.supabase.co 就说明整代产物都是本地化之前的，
  // 补回它们只会把云端硬编码和 20MB 冗余一起搬进新包 —— 整批跳过。
  if (previous.length > 0 && (await looksLikeCloudGeneration(previous, before))) {
    const only = listAssets();
    fs.writeFileSync(
      path.join(DIST, MANIFEST),
      JSON.stringify({ generatedAt: new Date().toISOString(), count: only.length, assets: only }, null, 2),
    );
    console.log(
      `[carry-over] 上一版判定为「云端时期」产物（${previous.length} 个），整批跳过补回，本次产物共 ${only.length} 个`,
    );
    return;
  }

  // 并发补回：串行下载 1000+ 个 chunk 会把 CI（CF Pages 20 分钟构建上限）拖超时，
  // 2026-12-14 实测本地串行 ~6 分钟，云构建更慢。固定并发 8 + 总时间预算。
  const CONCURRENCY = Number(process.env.CARRY_OVER_CONCURRENCY || 8);
  const BUDGET_MS = Number(process.env.CARRY_OVER_BUDGET_MS || 240000);
  const deadline = Date.now() + BUDGET_MS;

  const queue = previous.filter(
    (f) => typeof f === 'string' && /^[A-Za-z0-9._-]+$/.test(f) && !before.has(f),
  );

  let carried = 0;
  let failed = 0;
  let purged = 0;
  let skipped = 0;
  const purgedList = [];

  async function handle(file) {
    if (Date.now() > deadline) {
      skipped += 1;
      return;
    }
    const dest = path.join(ASSETS, file);
    const ok = await download(`${ORIGIN}/assets/${file}`, dest);
    if (!ok) {
      failed += 1;
      return;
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
      return;
    }

    carried += 1;
  }

  let cursor = 0;
  const workers = Array.from({ length: Math.min(CONCURRENCY, queue.length || 1) }, async () => {
    while (cursor < queue.length) {
      const file = queue[cursor++];
      await handle(file);
    }
  });
  await Promise.all(workers);

  const all = listAssets();
  fs.writeFileSync(
    path.join(DIST, MANIFEST),
    JSON.stringify({ generatedAt: new Date().toISOString(), count: all.length, assets: all }, null, 2),
  );

  console.log(
    `[carry-over] 上一版 ${previous.length} 个，待补 ${queue.length} 个 → 补回 ${carried} 个，丢弃云端残留 ${purged} 个，失败 ${failed} 个，超预算跳过 ${skipped} 个，本次产物共 ${all.length} 个`,
  );
  if (purgedList.length) {
    console.log(`[carry-over] 已丢弃：${purgedList.join(', ')}`);
  }
}

main().catch((err) => {
  // 补回失败不应阻断部署
  console.warn('[carry-over] 执行异常，已忽略:', err?.message || err);
});
