#!/usr/bin/env node
/**
 * verify-live.mjs —— 线上产物「云端硬编码」复扫
 *
 * 用途：dist 本地干净 ≠ 线上干净。本脚本直接抓线上 HTML + 入口 chunk，
 *      按与 scripts/verify-no-cloud-refs.js 完全相同的口径复核，
 *      防止 CF Pages / 上海备用入口 残留旧的云端 Supabase 引用。
 *
 * 用法：
 *   node scripts/verify-live.mjs                      # 默认主域名
 *   node scripts/verify-live.mjs https://47.102.24.92:9025   # 指定入口
 *   node scripts/verify-live.mjs http://127.0.0.1:9025
 *
 * 退出码：0 = 干净；1 = 有残留（打印明细）
 */

import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';
import { ASSETS_MANIFEST_URL_PATH } from './lib/manifest-path.mjs';

const __dirname = path.dirname(fileURLToPath(import.meta.url));

const BASE = (process.argv[2] || 'https://ynzkzy.325218.xyz').replace(/\/+$/, '');
const EXPECT_ENTRY = process.env.EXPECT_ENTRY || ''; // 可选：期望的入口 chunk 名

// ── 与本地硬闸保持一致的口径 ─────────────────────────────
const CLOUD_REF = 'mnwzvtvyauyxwowjjsmf';
const LOCAL_HOST = 'pg.325218.xyz';
const LOCAL_BASE = 'https://pg.325218.xyz/lgdb';
const LOCAL_REF = 'zkzylocal';
const SUSPECT_HOSTS = [
  `${CLOUD_REF}.supabase.co`,
  '.supabase.co',
  '47.102.24.92:9025',
];
const JWT_RE = /eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}/g;

const TS = Date.now();
const results = [];
let failed = false;

function jwtRef(token) {
  try {
    const part = token.split('.')[1];
    const b64 = part.replace(/-/g, '+').replace(/_/g, '/');
    const pad = b64 + '='.repeat((4 - (b64.length % 4)) % 4);
    const obj = JSON.parse(Buffer.from(pad, 'base64').toString('utf8'));
    return obj.ref || null;
  } catch {
    return null;
  }
}

async function get(p) {
  const url = `${BASE}${p}${p.includes('?') ? '&' : '?'}__cb=${TS}`;
  const res = await fetch(url, {
    headers: { 'Cache-Control': 'no-cache', Pragma: 'no-cache' },
    redirect: 'follow',
  });
  const text = await res.text();
  return { url, status: res.status, text };
}

function inspectText(label, text) {
  const hits = [];
  if (text.includes(CLOUD_REF)) hits.push(`明文云端 ref「${CLOUD_REF}」`);
  for (const h of SUSPECT_HOSTS) {
    if (h.startsWith('.') && h === '.supabase.co') continue;
    if (text.includes(h)) hits.push(`云端/旧备用地址「${h}」`);
  }
  // .supabase.co 用正则，避免误伤源码里 'supabase.co/rest/v1/' 之类错误文本
  const m = text.match(/[a-z0-9-]{3,}\.supabase\.co(\/[\w./-]*)?/gi);
  if (m) hits.push(`*.supabase.co 命中 ${m.length} 处（${[...new Set(m)].slice(0, 3).join(', ')}）`);

  const refs = new Set();
  for (const token of text.match(JWT_RE) || []) {
    const r = jwtRef(token);
    if (r) refs.add(r);
  }
  for (const r of refs) {
    if (r !== LOCAL_REF) hits.push(`anon JWT ref="${r}"（应为 ${LOCAL_REF}）`);
  }
  return { hits, refs };
}

/** 从 HTML 里抽出所有 /assets/*.js 引用 */
function scriptSrcs(html) {
  const out = new Set();
  for (const m of html.matchAll(/(?:src|href)="(\/assets\/[^"]+\.js)"/g)) out.add(m[1]);
  return [...out];
}

function report(line) {
  results.push(line);
  console.log(line);
}

async function main() {
  console.log(`=== [live] 线上云端硬编码复扫 ===`);
  console.log(`目标: ${BASE}`);
  console.log('');

  // ① HTML 页面
  const pages = ['/', '/partner.html'];
  const entryScripts = new Set();
  for (const p of pages) {
    let r;
    try {
      r = await get(p);
    } catch (e) {
      report(`❌ ${p} 请求失败: ${e.message}`);
      failed = true;
      continue;
    }
    if (r.status !== 200) {
      report(`⚠️  ${p} HTTP ${r.status}（跳过内容检查）`);
      continue;
    }
    const { hits } = inspectText(p, r.text);
    const scripts = scriptSrcs(r.text);
    scripts.forEach((s) => entryScripts.add(s));
    const entry = scripts.find((s) => /\/assets\/main-[^/]+\.js$/.test(s));
    if (hits.length) {
      failed = true;
      report(`❌ ${p} 残留: ${hits.join('；')}`);
    } else {
      report(`✅ ${p} 干净（${r.text.length} 字节，入口 ${entry || '?'}）`);
    }
    if (entry && EXPECT_ENTRY && !entry.endsWith(EXPECT_ENTRY)) {
      failed = true;
      report(`❌ ${p} 入口 chunk 不匹配：线上 ${entry}，期望末尾 ${EXPECT_ENTRY}`);
    }
  }

  // ② 入口 chunk + supabase-vendor（anon key 主战场）
  const targets = [...entryScripts].filter((s) =>
    /\/assets\/(main-|supabase-vendor-|partner-|useVehicleTracking-|VehicleTracking-)/.test(s),
  );
  const globalRefs = new Set();
  let localBaseHits = 0;
  for (const t of targets) {
    let r;
    try {
      r = await get(t);
    } catch (e) {
      report(`❌ ${t} 请求失败: ${e.message}`);
      failed = true;
      continue;
    }
    if (r.status !== 200) {
      report(`⚠️  ${t} HTTP ${r.status}`);
      continue;
    }
    const { hits, refs } = inspectText(t, r.text);
    refs.forEach((x) => globalRefs.add(x));
    const lb = r.text.split(LOCAL_BASE).length - 1;
    localBaseHits += lb;
    if (hits.length) {
      failed = true;
      report(`❌ ${t} 残留: ${hits.join('；')}`);
    } else {
      report(`✅ ${t} 干净（基址 ${lb} 处，ref=${[...refs].join(',') || '-'}）`);
    }
  }

  // ③ 版本指纹
  try {
    // 文件名唯一事实源见 scripts/lib/manifest-path.mjs：
    // 构建产物是 assets-manifest.json（复数），此前这里写单数导致永远
    // 抓到站点兜底 HTML（Unexpected token '<'），版本指纹一直显示 "?"。
    const r = await get(ASSETS_MANIFEST_URL_PATH);
    if (r.status === 200) {
      const j = JSON.parse(r.text);
      // 构建侧（verify-build.js）写的是 timestamp / totalFiles / jsFiles[]，
      // 不是 generatedAt / count —— 字段名以产物为准，这里做兼容读取。
      const at = j.timestamp ?? j.generatedAt ?? '?';
      const count = j.totalFiles ?? (j.jsFiles || []).length;
      report(`📦 manifest generatedAt=${at} count=${count}`);
      if (at.startsWith('2026-12-12')) {
        report(`⚠️  generatedAt 仍为 2026-12-12（上一代产物，站点未重新构建）`);
      }
    } else {
      report(`⚠️  manifest HTTP ${r.status}`);
    }
  } catch (e) {
    report(`⚠️  manifest 读取失败: ${e.message}`);
  }

  console.log('');
  console.log(`本地基址命中: ${localBaseHits} 处 (${LOCAL_BASE})`);
  console.log(`anon ref 集合: ${globalRefs.size ? [...globalRefs].join(',') : '(空)'}`);

  if (!localBaseHits) {
    failed = true;
    report(`❌ 产物内找不到本地基址 ${LOCAL_BASE}（.env 可能未生效）`);
  }
  if (!globalRefs.has(LOCAL_REF)) {
    failed = true;
    report(`❌ 产物内没有 ref=${LOCAL_REF} 的 anon JWT`);
  }

  console.log('');
  if (failed) {
    console.log('❌ 线上仍有云端残留或不一致，需重新发布');
    process.exit(1);
  }
  console.log('✅ 线上产物无云端硬编码残留');
}

main().catch((e) => {
  console.error('验证异常:', e);
  process.exit(1);
});
