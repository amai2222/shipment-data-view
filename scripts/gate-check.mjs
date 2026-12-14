#!/usr/bin/env node
/**
 * 门禁：不许变更差（ratchet gate）
 * ============================================================================
 * 设计取舍（重要，别改成「一次性清零」）
 * ----------------------------------------------------------------------------
 * 现状：`tsc --noEmit` 之所以长期 exit 0，是因为 tsconfig.app.json 把 strict /
 * noUnusedLocals 全关了，外加 185 个文件走 `relaxedSupabase = supabase as any`。
 * 用真实严格口径实测 939 条 error，其中 930 条是「未使用声明」，9 条是类型错。
 * ESLint 另有 582 条 error，而 build 链里根本没有 lint。
 *
 * 一天之内把 939 条清完不现实，硬卡「零 error」的结果只会是：
 *   所有人绕过门禁 / 门禁被注释掉 / 又回到「假绿」。
 *
 * 所以这里锁定的是「不更差」：
 *   - 记录一份基线（.gate-baseline.json），任何指标当前值 > 基线 → exit 1；
 *   - 当前值 < 基线 → 自动收紧基线下调，改善会沉淀下来，不会被人为放宽；
 *   - 想真正放宽必须显式 `--update-baseline`，会留下 diff 供 review。
 *
 * 指标：tsc error 总数（及按 TS 错误码分布）、ESLint error/warning 数、
 * `as any` 与 `: any` 出现次数。这是一条「止血带」，不是终点。
 * ============================================================================
 *
 * 用法：
 *   node scripts/gate-check.mjs                  # 校验（CI / build 用）
 *   node scripts/gate-check.mjs --update-baseline # 强制刷新基线
 */

import { execSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const ROOT = path.resolve(path.dirname(__filename), '..');
const BASELINE_PATH = path.join(ROOT, '.gate-baseline.json');
const REPORT_PATH = path.join(ROOT, 'docs', 'gate-report.md');
const UPDATE_BASELINE = process.argv.includes('--update-baseline');

const MAX_BUFFER = 256 * 1024 * 1024;

function run(cmd) {
  try {
    const stdout = execSync(cmd, {
      cwd: ROOT,
      encoding: 'utf8',
      maxBuffer: MAX_BUFFER,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    return { ok: true, output: stdout };
  } catch (err) {
    // tsc/eslint 有 error 时本来就是非 0，属于预期，不当作执行失败
    const stdout = err.stdout ? String(err.stdout) : '';
    const stderr = err.stderr ? String(err.stderr) : '';
    return { ok: false, output: `${stdout}\n${stderr}`, code: err.status };
  }
}

function countTscErrors() {
  const { ok, output, code } = run(
    'npx tsc --noEmit -p tsconfig.app.json --strict --noUnusedLocals --noUnusedParameters --pretty false',
  );
  const byCode = {};
  let total = 0;
  for (const line of output.split(/\r?\n/)) {
    const m = line.match(/error (TS\d+):/);
    if (!m) continue;
    total += 1;
    byCode[m[1]] = (byCode[m[1]] || 0) + 1;
  }
  const declared = output.match(/Found (\d+) errors?/);
  const result = declared ? Number(declared[1]) : total;

  // 防止「工具没跑起来」被误判为 0 error 并把基线收紧到 0
  if (!ok && result === 0) {
    throw new Error(`tsc 执行失败且未解析到任何 TS 错误（exit ${code}），拒绝据此更新基线：\n${output.slice(0, 2000)}`);
  }
  return { total: result, byCode, raw: output };
}

function countEslint() {
  const { output } = run('npx eslint src --format json');
  const start = output.indexOf('[');
  const end = output.lastIndexOf(']');
  if (start === -1 || end === -1) {
    throw new Error(`ESLint 未返回 JSON，无法统计：\n${output.slice(0, 2000)}`);
  }
  let results;
  try {
    results = JSON.parse(output.slice(start, end + 1));
  } catch (err) {
    throw new Error(`ESLint JSON 解析失败：${err.message}`);
  }
  // 空数组通常意味着路径写错/依赖缺失，而不是「零问题」
  if (!Array.isArray(results) || results.length === 0) {
    throw new Error('ESLint 返回空结果，疑似未真正扫描到 src，拒绝据此更新基线');
  }
  let errors = 0;
  let warnings = 0;
  for (const file of results) {
    errors += file.errorCount || 0;
    warnings += file.warningCount || 0;
  }
  return { errors, warnings };
}

/** 遍历 src 下所有 ts/tsx，统计 `as any` 与 `: any` 的字面出现次数。 */
function countAny() {
  const files = [];
  const walk = (dir) => {
    for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
      if (entry.name === 'node_modules' || entry.name.startsWith('.')) continue;
      const full = path.join(dir, entry.name);
      if (entry.isDirectory()) walk(full);
      else if (/\.tsx?$/.test(entry.name) && !/\.d\.ts$/.test(entry.name)) files.push(full);
    }
  };
  walk(path.join(ROOT, 'src'));

  let anyAs = 0;
  let anyColon = 0;
  const topFiles = [];
  for (const file of files) {
    const text = fs.readFileSync(file, 'utf8');
    const asCount = (text.match(/\bas\s+any\b/g) || []).length;
    const colonCount = (text.match(/:\s*any\b/g) || []).length;
    anyAs += asCount;
    anyColon += colonCount;
    if (asCount + colonCount > 0) {
      topFiles.push({ file: path.relative(ROOT, file).replace(/\\/g, '/'), count: asCount + colonCount });
    }
  }
  topFiles.sort((a, b) => b.count - a.count);
  return { anyAs, anyColon, topFiles };
}

function readBaseline() {
  if (!fs.existsSync(BASELINE_PATH)) return null;
  try {
    return JSON.parse(fs.readFileSync(BASELINE_PATH, 'utf8'));
  } catch (err) {
    throw new Error(`.gate-baseline.json 解析失败：${err.message}`);
  }
}

function writeBaseline(metrics) {
  const payload = {
    note: '门禁基线：指标只允许下降。由 scripts/gate-check.mjs 自动收紧，勿手改放宽。',
    updatedAt: new Date().toISOString(),
    tscErrors: metrics.tscErrors,
    tscByCode: metrics.tscByCode,
    eslintErrors: metrics.eslintErrors,
    eslintWarnings: metrics.eslintWarnings,
    anyAs: metrics.anyAs,
    anyColon: metrics.anyColon,
  };
  fs.writeFileSync(BASELINE_PATH, `${JSON.stringify(payload, null, 2)}\n`, 'utf8');
}

const METRIC_LABELS = {
  tscErrors: 'tsc error 总数',
  eslintErrors: 'ESLint error',
  eslintWarnings: 'ESLint warning',
  anyAs: '`as any` 次数',
  anyColon: '`: any` 次数',
};

function main() {
  console.log('🚦 门禁检查（不许变更差）...\n');
  console.log('   [1/3] tsc --strict --noUnusedLocals ...');
  const tsc = countTscErrors();
  console.log(`         → ${tsc.total} errors`);
  console.log('   [2/3] eslint src ...');
  const lint = countEslint();
  console.log(`         → ${lint.errors} errors / ${lint.warnings} warnings`);
  console.log('   [3/3] 统计 any 逃逸 ...');
  const any = countAny();
  console.log(`         → as any ${any.anyAs} / : any ${any.anyColon}\n`);

  const current = {
    tscErrors: tsc.total,
    tscByCode: tsc.byCode,
    eslintErrors: lint.errors,
    eslintWarnings: lint.warnings,
    anyAs: any.anyAs,
    anyColon: any.anyColon,
  };

  const baseline = readBaseline();
  const rows = [];
  let regressed = false;
  let tightened = false;
  let baselineCreated = false;

  if (!baseline) {
    baselineCreated = true;
    writeBaseline(current);
    console.log('📌 未找到 .gate-baseline.json —— 已按当前值建立基线（后续只许下降）\n');
    for (const key of Object.keys(METRIC_LABELS)) {
      rows.push({ key, current: current[key], baseline: current[key], delta: 0, status: '基线' });
    }
  } else {
    const next = {
      ...baseline,
      tscByCode: { ...(baseline.tscByCode || {}) },
    };
    for (const key of Object.keys(METRIC_LABELS)) {
      const cur = current[key] ?? 0;
      const base = baseline[key] ?? 0;
      const delta = cur - base;
      let status = '持平';
      if (delta > 0) {
        status = '❌ 恶化';
        regressed = true;
      } else if (delta < 0) {
        status = '✅ 收紧';
        tightened = true;
        next[key] = cur; // 自动把基线下调
      }
      rows.push({ key, current: cur, baseline: base, delta, status });
    }

    if (regressed) {
      // 恶化时只更新因改善而收紧的指标，恶化指标保持原基线
      const merged = { ...baseline, tscByCode: next.tscByCode };
      for (const row of rows) {
        if (row.delta < 0) merged[row.key] = row.current;
        else merged[row.key] = row.baseline ?? row.current;
      }
      merged.updatedAt = new Date().toISOString();
      fs.writeFileSync(BASELINE_PATH, `${JSON.stringify(merged, null, 2)}\n`, 'utf8');
    } else if (tightened) {
      writeBaseline(current);
      console.log('📉 指标较基线下降 —— 基线已自动收紧（改善被固化）\n');
    } else if (UPDATE_BASELINE) {
      writeBaseline(current);
      console.log('📝 已按 --update-baseline 强制刷新基线\n');
    }
  }

  if (UPDATE_BASELINE) {
    writeBaseline(current);
    console.log('📝 已按 --update-baseline 强制刷新基线\n');
    regressed = false;
    rows.forEach((row) => {
      row.baseline = row.current;
      row.delta = 0;
      row.status = '已刷新';
    });
  }

  // ---------------- 控制台表格 ----------------
  const pad = (s, n) => String(s).padEnd(n, ' ');
  console.log(`${pad('指标', 20)} ${pad('当前', 8)} ${pad('基线', 8)} ${pad('变化', 8)} 状态`);
  console.log('-'.repeat(58));
  for (const row of rows) {
    const deltaText = row.delta > 0 ? `+${row.delta}` : row.delta < 0 ? `${row.delta}` : '0';
    console.log(`${pad(METRIC_LABELS[row.key], 20)} ${pad(row.current, 8)} ${pad(row.baseline, 8)} ${pad(deltaText, 8)} ${row.status}`);
  }
  console.log('-'.repeat(58));

  // tsc 按错误码分布
  const codes = Object.entries(current.tscByCode).sort((a, b) => b[1] - a[1]);
  if (codes.length) {
    console.log('\ntsc error 按错误码分布：');
    for (const [code, count] of codes) console.log(`   ${code}: ${count}`);
  }

  if (any.topFiles.length) {
    console.log('\nany 逃逸 Top 5 文件：');
    for (const item of any.topFiles.slice(0, 5)) console.log(`   ${item.count} × ${item.file}`);
  }

  // ---------------- docs/gate-report.md ----------------
  fs.mkdirSync(path.dirname(REPORT_PATH), { recursive: true });
  const md = [];
  md.push('# 门禁报告（不更差）', '');
  md.push(`- 生成时间：${new Date().toISOString()}`);
  md.push(`- 基线文件：\`.gate-baseline.json\``);
  md.push(`- 结论：${regressed ? '❌ 未通过（有指标恶化）' : '✅ 通过'}`);
  md.push('');
  md.push('| 指标 | 当前 | 基线 | 变化 | 状态 |');
  md.push('| --- | ---: | ---: | ---: | --- |');
  for (const row of rows) {
    const deltaText = row.delta > 0 ? `+${row.delta}` : row.delta < 0 ? `${row.delta}` : '0';
    md.push(`| ${METRIC_LABELS[row.key]} | ${row.current} | ${row.baseline} | ${deltaText} | ${row.status} |`);
  }
  md.push('');
  md.push('## tsc error 分布', '');
  if (codes.length === 0) md.push('无');
  for (const [code, count] of codes) md.push(`- \`${code}\`: ${count}`);
  md.push('');
  md.push('## any 逃逸 Top 10', '');
  if (any.topFiles.length === 0) md.push('无');
  for (const item of any.topFiles.slice(0, 10)) md.push(`- ${item.count} × \`${item.file}\``);
  md.push('');
  md.push('> 说明：本门禁只锁定「不得更差」。当前 900+ 条 tsc 告警以「未使用声明」为主，');
  md.push('> 属于历史存量，清理由专项任务逐步推进（每清一批，基线自动收紧一批）。');
  fs.writeFileSync(REPORT_PATH, `${md.join('\n')}\n`, 'utf8');
  console.log(`\n📄 报告已写入 ${path.relative(ROOT, REPORT_PATH)}`);

  if (regressed && !UPDATE_BASELINE) {
    console.error('\n❌ 门禁失败：存在指标高于基线。请修掉新增问题，而不是放宽基线。');
    const worse = rows.filter((r) => r.delta > 0);
    for (const row of worse) {
      console.error(`   ${METRIC_LABELS[row.key]}: 当前 ${row.current} > 基线 ${row.baseline}（+${row.delta}）`);
    }
    process.exit(1);
  }

  if (baselineCreated) {
    console.log('\n✅ 基线已建立，门禁从下一次起生效。');
  } else {
    console.log('\n✅ 门禁通过：没有指标比基线更差。');
  }
}

main();
