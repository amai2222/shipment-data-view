#!/usr/bin/env node
/**
 * 构建期硬闸：禁止产物中出现云端 Supabase 硬编码
 *
 * 背景：2026-12-14 物流系统已全量本地化，云端项目 mnwzvtvyauyxwowjjsmf 已暂停。
 * 前端仍若有任何指向 *.supabase.co 的地址或云端 anon key，旧缓存页 / 备用入口
 * 一旦命中就会 401 PGRST301（JWSInvalidSignature），或在断网海外线时挂死。
 *
 * 检查项（FAIL 即中断构建，退出码 1）：
 *   1. 出现云端项目 ref 字面量 mnwzvtvyauyxwowjjsmf
 *   2. 出现任意 <sub>.supabase.co 主机名（带前导点，避免误伤 "supabase.co/rest/v1/" 这类错误文本匹配器）
 *   3. 出现云签发的 anon JWT（payload.ref != zkzylocal）
 *   4. bundle 中缺失本地基址 https://pg.325218.xyz/lgdb（防止 .env 被 CI 覆盖成空值）
 *
 * 说明：src 里 GlobalErrorHandler / main.tsx / resourceLoader 中有 "supabase.co/rest/v1/"
 * 字符串，仅用于匹配懒加载失败的响应文本，不打请求。本脚本用带点的正则区分，
 * 不会误报（实测 0 命中）。
 */

import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const ROOT = path.resolve(__dirname, '..');
const DIST = process.env.DIST_DIR ? path.resolve(process.env.DIST_DIR) : path.join(ROOT, 'dist');

const CLOUD_REF = 'mnwzvtvyauyxwowjjsmf';
const LOCAL_HOST = 'pg.325218.xyz';
const LOCAL_BASE = 'https://pg.325218.xyz/lgdb';
const LOCAL_REF = 'zkzylocal';

const TEXT_EXT = new Set(['.html', '.htm', '.js', '.mjs', '.cjs', '.json', '.css', '.txt', '.xml', '.webmanifest', '.map']);

const errors = [];
const warnings = [];

function walk(dir, out = []) {
  for (const name of fs.readdirSync(dir)) {
    const full = path.join(dir, name);
    const st = fs.statSync(full);
    if (st.isDirectory()) walk(full, out);
    else out.push({ full, size: st.size });
  }
  return out;
}

function decodeJwtRef(token) {
  try {
    const payload = token.split('.')[1];
    if (!payload) return null;
    const json = JSON.parse(Buffer.from(payload.replace(/-/g, '+').replace(/_/g, '/'), 'base64').toString('utf8'));
    return { ref: json.ref || null, role: json.role || null, iss: json.iss || null };
  } catch (_) {
    return null;
  }
}

function main() {
  if (!fs.existsSync(DIST)) {
    console.error('❌ [no-cloud] dist 不存在，无法校验（先跑 vite build）');
    process.exit(1);
  }

  const files = walk(DIST).filter((f) => TEXT_EXT.has(path.extname(f.full).toLowerCase()));
  const scanned = { files: files.length, bytes: 0 };

  let localBaseHits = 0;
  const anonRefs = new Set();

  for (const { full, size } of files) {
    const rel = path.relative(ROOT, full).replace(/\\/g, '/');
    let text;
    try {
      text = fs.readFileSync(full, 'utf8');
    } catch (_) {
      continue;
    }
    scanned.bytes += size;

    // 1. 云端 ref 字面量
    if (text.includes(CLOUD_REF)) {
      const lines = text.split(/\r?\n/);
      const hits = lines.filter((l) => l.includes(CLOUD_REF)).length;
      errors.push(`${rel}: 命中云端 ref "${CLOUD_REF}"（${hits} 行）`);
    }

    // 2. 任意 <sub>.supabase.co（带前导点的真实主机名）
    const hostRe = /[a-z0-9-]{3,}\.supabase\.co(\/[\w./-]*)?/gi;
    let m;
    const hostSet = new Set();
    while ((m = hostRe.exec(text)) !== null) hostSet.add(m[0].slice(0, 60));
    for (const h of hostSet) errors.push(`${rel}: 命中云端主机 "${h}"`);

    // 3. anon JWT 的 ref 声明
    const jwtRe = /eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/g;
    let j;
    while ((j = jwtRe.exec(text)) !== null) {
      const info = decodeJwtRef(j[0]);
      if (info && info.role === 'anon' && info.ref) {
        anonRefs.add(info.ref);
        if (info.ref !== LOCAL_REF) {
          errors.push(`${rel}: anon JWT ref="${info.ref}"，应为本地 "${LOCAL_REF}"`);
        }
      }
    }

    // 4. 本地基址存在性
    if (text.includes(LOCAL_BASE)) localBaseHits += 1;
    if (text.includes(`dns-prefetch" href="https://${LOCAL_HOST}`) || text.includes(`preconnect" href="https://${LOCAL_HOST}`)) {
      // HTML 预连接指向本地，正常
    }
  }

  if (localBaseHits === 0) {
    errors.push(`产物内没有任何 "${LOCAL_BASE}"，.env 可能被 CI/env 覆盖成空值（检查 VITE_SUPABASE_URL）`);
  }
  if (anonRefs.size === 0) {
    errors.push('产物内未找到 anon JWT，VITE_SUPABASE_ANON_KEY 可能未注入');
  }

  console.log('=== [no-cloud] 云端硬编码检查 ===');
  console.log(`扫描文件: ${scanned.files} 个，${(scanned.bytes / 1024 / 1024).toFixed(2)} MB`);
  console.log(`本地基址命中: ${localBaseHits} 处 (${LOCAL_BASE})`);
  console.log(`anon ref 集合: ${[...anonRefs].join(', ') || '(none)'}`);

  for (const w of warnings) console.warn(`⚠️  ${w}`);

  if (errors.length) {
    console.error('\n❌ 发现云端残留，构建中止：');
    for (const e of errors) console.error(`   - ${e}`);
    console.error('\n修复方向：检查 .env / .env.local 的 VITE_SUPABASE_URL / VITE_SUPABASE_ANON_KEY / VITE_SUPABASE_PROJECT_ID，');
    console.error('以及 index.html / partner.html 的 CSP、dns-prefetch、preconnect。');
    process.exit(1);
  }

  console.log('✅ 无云端硬编码残留');
}

main();
