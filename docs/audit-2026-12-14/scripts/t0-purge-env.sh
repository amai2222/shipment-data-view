#!/usr/bin/env bash
# ============================================================================
# t0-purge-env.sh — 停止跟踪 env 文件 + 修正 .gitignore 反向放行 + 报告打码自检
#
# 对应报告：docs/audit-2026-12-14/02-security.md P0-1 子项 / 99-summary.md §1.4-6
#
# 前提：这一步**不替代**密钥轮换（t0-rotate-jwt.sh）。顺序固定：
#   T+0 轮换 → T+0 转 private → T+1h 处理 fork → T+24h filter-repo → 本脚本（git rm --cached）
#   本脚本可随时执行，但它只防止"未来提交继续带着密钥"，对已流出的旧值无效。
#
# 用法（仓库根目录，Windows Git Bash 或 Linux 均可）：
#   bash docs/audit-2026-12-14/scripts/t0-purge-env.sh          # 默认干跑
#   DRY_RUN=0 bash .../t0-purge-env.sh                          # 真正执行（只改索引与 .gitignore，不 commit）
#
# 本脚本**不会** git commit / push —— 由你审阅 diff 后自行提交。
# ============================================================================
set -euo pipefail

DRY_RUN="${DRY_RUN:-1}"
export MSYS_NO_PATHCONV=1   # 防 Windows Git Bash 把 a:b 当路径处理

say()  { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
run()  { if [ "$DRY_RUN" = "0" ]; then eval "$@"; else printf '  [dry] %s\n' "$*"; fi; }

ENV_FILES=(.env .env.local .env.bak-20261206)

# ------------------------------------------------------------ 0. 前置
say "0. 前置检查"
git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "不在 git 仓库内"
BRANCH="$(git rev-parse --abbrev-ref HEAD)"
ok "当前分支 $BRANCH"
if [ -n "$(git status --porcelain | head -1)" ]; then
  warn "工作区不干净（$(git status --porcelain | wc -l) 项变更）——建议先提交或 stash，避免混进同一次提交"
fi

# ------------------------------------------- 1. 确认哪些 env 文件被跟踪
say "1. 当前被 git 跟踪的 env 文件"
TRACKED=()
for f in "${ENV_FILES[@]}"; do
  if git ls-files --error-unmatch "$f" >/dev/null 2>&1; then
    TRACKED+=("$f"); ok "已跟踪：$f"
  else
    printf '  - 未跟踪：%s\n' "$f"
  fi
done
[ ${#TRACKED[@]} -gt 0 ] || { warn "三个 env 文件都没被跟踪，本步无事可做"; }

# ---------------------------------------- 2. 修正 .gitignore 反向放行
say "2. 修正 .gitignore（去掉 !.env / !.env.local 反向放行）"
if [ ! -f .gitignore ]; then
  warn ".gitignore 不存在，将新建"
  run "printf '%s\n' '.env*' '!.env.example' > .gitignore"
else
  grep -n '^!' .gitignore | sed 's/^/  现状 /' || true
  run "cp .gitignore '.gitignore.bak-$(date +%Y%m%d-%H%M%S)'"
  run "sed -i -E '/^![.]env(\\.local)?[[:space:]]*$/d' .gitignore"
  if ! grep -qE '^[.]env\*[[:space:]]*$' .gitignore; then
    run "printf '\n# env 一律不入库（P0-SEC-1）：密钥只在部署机与 secrets 中存在\n.env*\n!.env.example\n' >> .gitignore"
  fi
  ok "已移除反向放行，并追加 .env* 规则"
fi
if [ "$DRY_RUN" = "0" ]; then
  echo "  --- 修改后 .gitignore（含 env 相关行）---"
  grep -n 'env' .gitignore | sed 's/^/    /' || true
fi

# ------------------------------------- 3. 停止跟踪（保留本地文件）
say "3. git rm --cached（本地文件保留，只退出版本控制）"
for f in "${TRACKED[@]:-}"; do
  [ -n "$f" ] || continue
  run "git rm --cached --quiet '$f'"
  ok "已退出索引：$f"
done
warn "git 历史里的旧 blob 仍存在 —— 那要靠 T+24h 的 filter-repo 清，不是这一步"

# --------------------------------- 4. 报告打码自检（防审计报告二次泄漏）
say "4. 审计报告打码自检"
LEAK=0
if grep -rIn --include='*.md' -E 'zkzy-local-jwt-secret-[A-Za-z0-9]{4,}' docs/audit-2026-12-14/ 2>/dev/null | grep -v 'REDACTED' | head -5; then
  warn "docs/audit-2026-12-14 中仍有明文 secret"; LEAK=1
fi
if grep -rIl --include='*.md' --include='*.ts' --include='*.tsx' --include='*.js' \
    'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9' . \
    --exclude-dir=.git --exclude-dir=node_modules --exclude-dir=dist 2>/dev/null | grep -vE '^\./\.env' | head -5; then
  warn "上面文件含 anon JWT 字面量：仅当为测试用假 token（如 entryHandoff.test.ts 的 {\"sub\":\"123\"}）可保留，真实 key 必须删除"
fi
[ "$LEAK" = "0" ] && ok "未发现明文 secret（已批量替换为 <REDACTED-39char>）"

# ------------------------------------------------ 5. 后续动作
say "5. 还需你手工完成（本脚本不代做）"
cat <<'EOF'
  1) 审阅 diff：git diff --cached --stat && git diff .gitignore
  2) 提交（自行执行，脚本不代提交）：
       git commit -m "chore(security): stop tracking .env files, fix gitignore whitelist (audit P0-SEC-1)"
  3) 确认远端已转 private 后再推：
       gh repo edit amai2222/shipment-data-view --visibility private --accept-visibility-change-consequences
  4) fork xubillde/shipment-data-view 删除或提交 GitHub Support 敏感数据清除（上游 owner 删不掉 fork）
  5) 全员重 clone 前不要 filter-repo；filter-repo 命令与成本见 99-summary.md §0
  6) 部署机需要 .env 时，改由 secrets / 服务器本地文件注入，不要再进仓库
EOF

say "完成（DRY_RUN=$DRY_RUN）"
