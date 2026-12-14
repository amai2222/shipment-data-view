#!/usr/bin/env bash
# cf-pages-deploy.sh —— 绕过 Git 集成，直接上传本地已验收的 dist 到 Cloudflare Pages
#
# 背景：Cloudflare Pages 的 Git 自动部署未响应 push（线上 manifest 长时间停在旧版本），
#      本脚本用 Pages Direct Upload 通道强制把本地产物推上去。
#
# 需要环境变量（Cloudflare Dashboard → My Profile → API Tokens 创建，权限
#   Account → Cloudflare Pages → Edit）：
#     CLOUDFLARE_API_TOKEN   必填
#     CLOUDFLARE_ACCOUNT_ID  必填（Dashboard 右下角 / URL 里那串 32 位 hex）
#     CF_PAGES_PROJECT       选填，默认 shipment-data-view
#     CF_PAGES_BRANCH        选填，默认 main（必须是项目的生产分支）
#
# 用法：
#   CLOUDFLARE_API_TOKEN=xxx CLOUDFLARE_ACCOUNT_ID=yyy bash scripts/cf-pages-deploy.sh
#   # 只看构建是否干净、不发布：
#   DRY_RUN=1 bash scripts/cf-pages-deploy.sh

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

PROJECT="${CF_PAGES_PROJECT:-shipment-data-view}"
BRANCH="${CF_PAGES_BRANCH:-main}"
SITE="${CF_SITE_URL:-https://ynzkzy.325218.xyz}"
DRY_RUN="${DRY_RUN:-0}"

say() { printf '%s\n' "$*"; }
die() { printf '❌ %s\n' "$*" >&2; exit 1; }

say "=== [cf-pages] 发布前检查 ==="

# ── ① 产物存在 ─────────────────────────────────────────
[ -d dist ] || die "dist 不存在，先执行 npm run build"
[ -f dist/index.html ] || die "dist/index.html 缺失"
ASSET_N=$(ls dist/assets 2>/dev/null | wc -l | tr -d ' ')
[ "$ASSET_N" -gt 0 ] || die "dist/assets 为空"
say "产物: dist（assets ${ASSET_N} 个）"

# ── ② 本地硬闸（与 npm run build 末尾同一套）────────────
say ""
say "--- 本地云端硬编码检查"
node scripts/verify-no-cloud-refs.js || die "本地产物含云端硬编码，拒绝发布"

# ── ③ 记录当前线上版本，用于判断发布是否真的生效 ────────
say ""
say "--- 当前线上版本指纹"
BEFORE_MANIFEST="$(curl -s --max-time 20 "$SITE/assets-manifest.json?cb=$(date +%s)" || true)"
BEFORE_AT="$(printf '%s' "$BEFORE_MANIFEST" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(j.timestamp||j.generatedAt||"?")}catch{console.log("?")}})' 2>/dev/null || echo '?')"
BEFORE_ENTRY="$(curl -s --max-time 20 "$SITE/?cb=$(date +%s)" | grep -oE 'src="/assets/main-[^"]+\.js"' | head -1 | sed 's/src="//;s/"//' || true)"
say "manifest generatedAt = $BEFORE_AT"
say "入口 chunk           = ${BEFORE_ENTRY:-(未取到)}"

if [ "$DRY_RUN" = "1" ]; then
  say ""
  say "DRY_RUN=1，跳过发布。"
  exit 0
fi

# ── ④ 凭据 ─────────────────────────────────────────────
# 支持把凭据放在 $(git rev-parse --show-toplevel)/.cf-pages.env 或 ~/.cf-pages.env，
# 脚本自动加载（不覆盖已导出的环境变量）。文件权限请设 600，且不要提交到仓库。
for _cf_f in "$ROOT/.cf-pages.env" "$HOME/.cf-pages.env"; do
  if [ -f "$_cf_f" ]; then
    say "加载凭据文件: $_cf_f"
    set -a
    # shellcheck disable=SC1090
    . "$_cf_f"
    set +a
  fi
done

[ -n "${CLOUDFLARE_API_TOKEN:-}" ] || die "缺少 CLOUDFLARE_API_TOKEN（Dashboard → My Profile → API Tokens，权限 Account:Cloudflare Pages:Edit）"
[ -n "${CLOUDFLARE_ACCOUNT_ID:-}" ] || die "缺少 CLOUDFLARE_ACCOUNT_ID（Dashboard 右下角 32 位 hex）"
export CLOUDFLARE_API_TOKEN CLOUDFLARE_ACCOUNT_ID

# ── ⑤ 上传 ─────────────────────────────────────────────
say ""
say "--- 上传到 Pages 项目 ${PROJECT}（分支 ${BRANCH}）"
npx --yes wrangler@4 pages deploy dist \
  --project-name="$PROJECT" \
  --branch="$BRANCH" \
  --commit-dirty=true

# ── ⑥ 等待线上切换并复扫 ───────────────────────────────
say ""
say "--- 等待线上生效（最多 180s）"
CHANGED=0
for i in $(seq 1 36); do
  sleep 5
  NOW_AT="$(curl -s --max-time 15 "$SITE/assets-manifest.json?cb=$(date +%s)" \
    | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(j.timestamp||j.generatedAt||"?")}catch{console.log("?")}})' 2>/dev/null || echo '?')"
  NOW_ENTRY="$(curl -s --max-time 15 "$SITE/?cb=$(date +%s)" | grep -oE 'src="/assets/main-[^"]+\.js"' | head -1 | sed 's/src="//;s/"//' || true)"
  if [ "$NOW_ENTRY" != "${BEFORE_ENTRY:-}" ] && [ -n "$NOW_ENTRY" ]; then
    say "[$((i*5))s] 已切换：manifest=$NOW_AT entry=$NOW_ENTRY"
    CHANGED=1
    break
  fi
  say "[$((i*5))s] manifest=$NOW_AT entry=${NOW_ENTRY:-?}（未变）"
done

if [ "$CHANGED" = "0" ]; then
  say ""
  say "⚠️ 线上入口 chunk 未变化。可能原因："
  say "   1) 自定义域名绑定的不是本项目 / 未绑定到最新 production 部署"
  say "   2) --branch 与项目生产分支不一致（production 分支需为 ${BRANCH}）"
  say "   3) Cloudflare 边缘缓存，稍等再跑 node scripts/verify-live.mjs"
fi

# ── ⑦ 复扫 ─────────────────────────────────────────────
say ""
node scripts/verify-live.mjs "$SITE" || {
  say ""
  die "线上复扫未通过，见上方明细"
}

say ""
say "🎯 完成：${SITE} 已指向无云端硬编码的产物"