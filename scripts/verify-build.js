#!/usr/bin/env node
// 构建验证脚本
// 确保所有关键文件都被正确构建
//
// 2026-12-14 审计修复：
//   原实现只读 dist/index.html，partner.html 与 clear-cache.html 零校验。
//   合作方门户（partner.html）引用缺失 chunk 时会白屏，而构建照样「通过」。
//   现在遍历 dist 下所有 *.html，逐个解析 script src / link href
//   （含 modulepreload、preload），任何一个 js/css 不存在或为空即 exit 1。

import fs from 'fs';
import path from 'path';
import { fileURLToPath } from 'url';
import { ASSETS_MANIFEST_FILENAME } from './lib/manifest-path.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);

const distDir = path.join(__dirname, '..', 'dist');
const assetsDir = path.join(distDir, 'assets');

// 确保 _headers 文件被复制到 dist 目录
const publicHeadersPath = path.join(__dirname, '..', 'public', '_headers');
const distHeadersPath = path.join(distDir, '_headers');

if (fs.existsSync(publicHeadersPath)) {
  if (!fs.existsSync(distHeadersPath)) {
    fs.copyFileSync(publicHeadersPath, distHeadersPath);
    console.log('✅ 已复制 _headers 文件到 dist 目录');
  }
}

console.log('🔍 开始验证构建结果...\n');

// 检查 dist 目录是否存在
if (!fs.existsSync(distDir)) {
  console.error('❌ 错误: dist 目录不存在！请先运行 npm run build');
  process.exit(1);
}

// ---------------------------------------------------------------
// 1. 入口 HTML：index.html 必须存在（原有检查项，保留）
// ---------------------------------------------------------------
const indexHtml = path.join(distDir, 'index.html');
if (!fs.existsSync(indexHtml)) {
  console.error('❌ 错误: index.html 不存在！');
  process.exit(1);
}
console.log('✅ index.html 存在');

// 检查 assets 目录
if (!fs.existsSync(assetsDir)) {
  console.error('❌ 错误: assets 目录不存在！');
  process.exit(1);
}
console.log('✅ assets 目录存在');

// ---------------------------------------------------------------
// 2. 遍历 dist 下所有 *.html，逐个校验资源引用
// ---------------------------------------------------------------
const htmlFiles = fs
  .readdirSync(distDir)
  .filter((f) => f.endsWith('.html') && fs.statSync(path.join(distDir, f)).isFile())
  .sort();

const ATTR_RE = /\b(?:src|href)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'=<>`]+))/g;
const RESOURCE_RE = /\.(?:js|css)(?:[?#].*)?$/i;

/** 把 HTML 里的引用解析成 dist 下的绝对路径；外部 URL 返回 null。 */
function resolveRef(rawRef, ownerHtml) {
  const value = String(rawRef).trim();
  if (!value) return null;
  if (/^(?:[a-z]+:)?\/\//i.test(value)) return null; // http(s) / 协议相对
  if (/^(?:data|blob|mailto|tel|javascript):/i.test(value)) return null;
  if (!RESOURCE_RE.test(value)) return null;

  const clean = value.split('#')[0].split('?')[0];
  const relative = clean.replace(/^\.\//, '').replace(/^\//, '');
  return {
    raw: value,
    ownerHtml,
    abs: path.resolve(distDir, relative),
  };
}

const missing = [];
const referenced = new Set();
let totalRefs = 0;

for (const htmlName of htmlFiles) {
  const htmlPath = path.join(distDir, htmlName);
  const content = fs.readFileSync(htmlPath, 'utf-8');

  if (content.trim().length === 0) {
    missing.push({ html: htmlName, raw: '(整个 HTML 为空)', abs: htmlPath, reason: '文件为空' });
    continue;
  }

  let match;
  let refCount = 0;
  ATTR_RE.lastIndex = 0;
  while ((match = ATTR_RE.exec(content)) !== null) {
    const rawRef = match[1] ?? match[2] ?? match[3] ?? '';
    const resolved = resolveRef(rawRef, htmlName);
    if (!resolved) continue;

    totalRefs += 1;
    refCount += 1;
    referenced.add(path.basename(resolved.abs));

    if (!fs.existsSync(resolved.abs)) {
      missing.push({ html: htmlName, raw: resolved.raw, abs: resolved.abs, reason: '文件不存在' });
      continue;
    }
    if (fs.statSync(resolved.abs).size === 0) {
      missing.push({ html: htmlName, raw: resolved.raw, abs: resolved.abs, reason: '文件为空' });
    }
  }

  console.log(`✅ ${htmlName}: ${refCount} 个 js/css 引用均可解析`);
}

console.log(`\n🧾 共检查 ${htmlFiles.length} 个 HTML、${totalRefs} 个资源引用`);

if (missing.length > 0) {
  console.error('\n❌ 以下资源在 HTML 中被引用但产物里缺失或为空：');
  for (const item of missing) {
    console.error(`   - [${item.html}] ${item.raw}  →  ${item.reason}`);
    console.error(`     期望路径: ${path.relative(distDir, item.abs)}`);
  }
  console.error(`\n❌ 共 ${missing.length} 个问题，构建验证失败。`);
  process.exit(1);
}

// ---------------------------------------------------------------
// 3. assets 目录盘点（原有输出保留）
// ---------------------------------------------------------------
const assetFiles = fs.readdirSync(assetsDir);
const jsAssetFiles = assetFiles.filter((f) => f.endsWith('.js'));
const cssFiles = assetFiles.filter((f) => f.endsWith('.css'));

console.log(`\n📦 assets 目录包含 ${assetFiles.length} 个文件（JS ${jsAssetFiles.length} / CSS ${cssFiles.length}）`);
jsAssetFiles.forEach((file) => {
  const stats = fs.statSync(path.join(assetsDir, file));
  console.log(`   ✅ ${file} (${(stats.size / 1024).toFixed(2)} KB)`);
});

if (jsAssetFiles.length === 0) {
  console.error('❌ 错误: assets 目录中没有 JavaScript 文件！');
  process.exit(1);
}
if (cssFiles.length === 0) {
  console.error('❌ 错误: assets 目录中没有 CSS 文件！');
  process.exit(1);
}

// 未被任何 HTML 直接引用的 JS（大概率是动态导入），仅提示
const unreferencedFiles = jsAssetFiles.filter((file) => !referenced.has(file));
if (unreferencedFiles.length > 0) {
  console.log(`\n📋 ${unreferencedFiles.length} 个未在任何 HTML 中直接引用的 JS（可能是动态导入）：`);
  unreferencedFiles.slice(0, 20).forEach((file) => console.log(`   ℹ️  ${file}`));
  if (unreferencedFiles.length > 20) {
    console.log(`   ℹ️  …… 其余 ${unreferencedFiles.length - 20} 个省略`);
  }
}

// ---------------------------------------------------------------
// 4. 目录结构检查
// ---------------------------------------------------------------
console.log('\n📂 验证目录结构...');
const distStructure = {
  'index.html': fs.existsSync(indexHtml),
  'assets/': fs.existsSync(assetsDir),
  'assets/*.js': jsAssetFiles.length > 0,
  'assets/*.css': cssFiles.length > 0,
  'partner.html': htmlFiles.includes('partner.html'),
};

let structureValid = true;
for (const [item, exists] of Object.entries(distStructure)) {
  if (exists) {
    console.log(`   ✅ ${item}`);
  } else {
    console.error(`   ❌ ${item} 缺失`);
    structureValid = false;
  }
}

// ---------------------------------------------------------------
// 5. Cloudflare Pages 部署兼容性
// ---------------------------------------------------------------
console.log('\n🌐 Cloudflare Pages 部署兼容性检查...');
console.log('   📦 构建输出目录: dist/');
console.log('   📁 assets 目录位置: dist/assets/');
console.log('   ✅ Cloudflare Pages 会部署整个 dist 目录（包括所有子目录）');

// ---------------------------------------------------------------
// 6. 生成 assets 清单
// ---------------------------------------------------------------
console.log(`\n📋 生成 assets 文件清单（${ASSETS_MANIFEST_FILENAME}）...`);
const describe = (file) => {
  const stats = fs.statSync(path.join(assetsDir, file));
  return { name: file, size: stats.size, sizeKB: (stats.size / 1024).toFixed(2) };
};

const assetsManifest = {
  timestamp: new Date().toISOString(),
  totalFiles: assetFiles.length,
  htmlFiles,
  jsFiles: jsAssetFiles.map(describe),
  cssFiles: cssFiles.map(describe),
  otherFiles: assetFiles.filter((f) => !f.endsWith('.js') && !f.endsWith('.css')).map(describe),
};

// 保存清单到 dist 目录（carry-over-assets.mjs 下次部署会从线上读取这份文件）
const manifestPath = path.join(distDir, ASSETS_MANIFEST_FILENAME);
fs.writeFileSync(manifestPath, JSON.stringify(assetsManifest, null, 2), 'utf-8');
console.log(`   ✅ 已生成 ${ASSETS_MANIFEST_FILENAME}（${assetsManifest.jsFiles.length} 个 JS 文件）`);

// ---------------------------------------------------------------
// 7. 总结
// ---------------------------------------------------------------
console.log('\n📊 验证总结:');
console.log(`   📄 HTML 文件: ${htmlFiles.length} (${htmlFiles.join(', ')})`);
console.log(`   📦 assets 总文件数: ${assetFiles.length}`);
console.log(`   📄 JavaScript 文件: ${jsAssetFiles.length}`);
console.log(`   🎨 CSS 文件: ${cssFiles.length}`);
console.log(`   🔗 HTML 引用总数: ${totalRefs}`);
console.log(`   🔄 未被直接引用的 JS: ${unreferencedFiles.length}`);

if (structureValid) {
  console.log('\n✅ 构建验证通过！所有 HTML 的资源引用均存在，目录结构正确。');
  console.log('✅ 可以安全部署到 Cloudflare Pages！');
  process.exit(0);
} else {
  console.error('\n❌ 构建验证失败！请检查构建配置。');
  process.exit(1);
}
