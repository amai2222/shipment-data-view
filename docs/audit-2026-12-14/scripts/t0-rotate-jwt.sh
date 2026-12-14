#!/usr/bin/env bash
# ============================================================================
# t0-rotate-jwt.sh — T+0 止血：轮换 GoTrue JWT 签名密钥并重签全部令牌
#
# 对应报告：docs/audit-2026-12-14/02-security.md P0-1 / 99-summary.md §0、§1.4-1
#
# 为什么必须做：仓库 amai2222/shipment-data-view 为 public，.env:3 注释行内嵌的
#   GOTRUE_JWT_SECRET 已可被任何人匿名下载（实测 raw HTTP 200 / 1647 B），
#   转 private、删 fork、filter-repo 都不能让已流出的字符串失效 —— 只有轮换能止血。
#
# 运行位置：跑 GoTrue 容器的那台机器（ymzkzy/ubantu），不是 Windows 开发机。
#   bash docs/audit-2026-12-14/scripts/t0-rotate-jwt.sh          # 默认干跑，只打印计划
#   DRY_RUN=0 bash .../t0-rotate-jwt.sh                          # 真正执行
#
# 影响面（执行前必须知道）：
#   1) 旧 secret 签发的所有 access token 立刻失效 → 全站在线用户下一跳被踢，
#      需自签新 access/refresh 或重新登录；refresh token 表若用同一 secret 签也一并失效。
#   2) 必须重新 `npm run build` 再上传 CF Pages（走 Direct Upload，不经 CI），
#      因为 vite.config.ts 的 pin() 只从仓库 .env 取值烧进产物。
#   3) 轮换前先把 .env 备份到**仓库外**（脚本默认 /opt/zkzy-jwt-rotate-<ts>/），
#      仓库内任何 .env* 备份文件都会被 git 跟踪 = 二次泄漏。
# ============================================================================
set -euo pipefail

DRY_RUN="${DRY_RUN:-1}"
CONTAINER="${GOTRUE_CONTAINER:-zkzy-auth}"
ENV_FILE="${ENV_FILE:-.env}"
MINT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/mint-local-keys.mjs"
STAMP="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="${BACKUP_DIR:-/opt/zkzy-jwt-rotate-$STAMP}"

say()  { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }
ok()   { printf '  \033[32m✓\033[0m %s\n' "$*"; }
warn() { printf '  \033[33m!\033[0m %s\n' "$*"; }
die()  { printf '  \033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
run()  { if [ "$DRY_RUN" = "0" ]; then eval "$@"; else printf '  [dry] %s\n' "$*"; fi; }

# ---------------------------------------------------------------- 0. 前置检查
say "0. 前置检查"
command -v node  >/dev/null || die "找不到 node（签名脚本需要）"
command -v openssl >/dev/null || die "找不到 openssl（生成密钥需要）"
[ -f "$ENV_FILE" ] || die "找不到 $ENV_FILE（在仓库根目录运行）"
[ -f "$MINT" ]     || die "找不到 mint-local-keys.mjs"
docker inspect "$CONTAINER" >/dev/null 2>&1 || die "容器 $CONTAINER 不存在（用 GOTRUE_CONTAINER= 指定）"
ok "node $(node -v) / openssl $(openssl version | awk '{print $2}') / 容器 $CONTAINER 存在"

CUR_SECRET_IN_CONTAINER="$(docker exec "$CONTAINER" printenv GOTRUE_JWT_SECRET 2>/dev/null || true)"
if [ -n "$CUR_SECRET_IN_CONTAINER" ]; then
  ok "容器内 GOTRUE_JWT_SECRET 长度=${#CUR_SECRET_IN_CONTAINER}（值不打印）"
else
  warn "容器内读不到 GOTRUE_JWT_SECRET —— 可能变量名不同或用 env_file 注入，请先确认"
fi

# ------------------------------------------------- 1. 备份（必须留在仓库外）
say "1. 备份到仓库外：$BACKUP_DIR"
run "mkdir -p '$BACKUP_DIR'"
run "cp '$ENV_FILE' '$BACKUP_DIR/env.bak'"
run "docker inspect '$CONTAINER' > '$BACKUP_DIR/container-inspect.json'"
ok "备份路径 $BACKUP_DIR（含 env.bak 与 container-inspect.json）"

# --------------------------------------------------------- 2. 生成新密钥
say "2. 生成新 secret（64 字符 hex，HS256 足够）"
NEW_SECRET="$(openssl rand -hex 32)"
[ ${#NEW_SECRET} -eq 64 ] || die "密钥生成异常"
ok "新 secret 长度=${#NEW_SECRET}（仅内存持有，不落盘到仓库）"
if [ "$DRY_RUN" = "0" ]; then
  umask 077; printf '%s' "$NEW_SECRET" > "$BACKUP_DIR/new-secret.txt"
  ok "已写入 $BACKUP_DIR/new-secret.txt（权限 600，事后由你决定保留或销毁）"
fi

# --------------------------------------------------- 3. 重签 anon / service
say "3. 用新 secret 重签令牌（复用旧 anon 的 iss/ref 等 claims）"
TOKENS="$(node "$MINT" --secret "$NEW_SECRET" --template "$ENV_FILE")" || die "签名失败"
NEW_ANON="$(printf '%s\n' "$TOKENS" | sed -n 's/^VITE_SUPABASE_ANON_KEY="\(.*\)"$/\1/p')"
NEW_SERVICE="$(printf '%s\n' "$TOKENS" | sed -n 's/^SUPABASE_SERVICE_ROLE_KEY="\(.*\)"$/\1/p')"
[ -n "$NEW_ANON" ] && [ -n "$NEW_SERVICE" ] || die "令牌解析失败"
ok "新 anon 长度=${#NEW_ANON} / 新 service_role 长度=${#NEW_SERVICE}"

# --------------------------------------------- 4. 把新 secret 落到 GoTrue
say "4. 更新 GoTrue 容器的 GOTRUE_JWT_SECRET"
COMPOSE_FILE="$(docker inspect "$CONTAINER" \
  --format '{{index .Config.Labels "com.docker.compose.project.config_files"}}' 2>/dev/null || true)"
COMPOSE_SVC="$(docker inspect "$CONTAINER" \
  --format '{{index .Config.Labels "com.docker.compose.service"}}' 2>/dev/null || true)"

if [ -n "$COMPOSE_FILE" ] && [ -f "${COMPOSE_FILE%%,*}" ]; then
  CFG="${COMPOSE_FILE%%,*}"
  ok "compose 文件：$CFG（service=${COMPOSE_SVC:-?}）"
  run "cp '$CFG' '$BACKUP_DIR/compose.bak'"
  if grep -q 'GOTRUE_JWT_SECRET' "$CFG"; then
    run "sed -i -E 's|^([[:space:]]*GOTRUE_JWT_SECRET[[:space:]]*[:=][[:space:]]*).*|\\1$NEW_SECRET|' '$CFG'"
    ok "已在 compose 中替换 GOTRUE_JWT_SECRET"
  else
    warn "$CFG 中没有 GOTRUE_JWT_SECRET 行，可能来自 .env/.env.gotrue；下面列出现场线索"
    grep -rn 'GOTRUE_JWT_SECRET' "$(dirname "$CFG")" 2>/dev/null | sed 's/=.*/=<VALUE>/' | head -5 || true
    die "请手工把新 secret 加到正确的 env 文件/变量，然后重跑本脚本的第 5 步"
  fi
  run "docker compose -f '$CFG' up -d --force-recreate ${COMPOSE_SVC:-}"
else
  warn "容器不是 compose 起的（无 compose 标签）—— 只能就地重建，需要你确认原始 docker run 参数"
  docker inspect "$CONTAINER" --format '{{json .Config.Env}}' \
    | tr ',' '\n' | grep -i 'GOTRUE\|JWT' | sed 's/=.*/=<VALUE>/' || true
  die "手工 docker run 场景未自动化：请带全部原参数（见上面 env 与 $BACKUP_DIR/container-inspect.json）重建容器并替换 secret"
fi

# --------------------------------------------------------- 5. 验证生效
say "5. 验证（容器内环境变量 + /health + 新旧令牌对照）"
if [ "$DRY_RUN" = "0" ]; then
  AFTER="$(docker exec "$CONTAINER" printenv GOTRUE_JWT_SECRET)"
  [ "$AFTER" = "$NEW_SECRET" ] && ok "容器内 secret 已更新" || die "容器内 secret 未更新（检查是否真的重建了容器）"

  PORT="$(docker port "$CONTAINER" 2>/dev/null | head -1 | sed -E 's/.*:([0-9]+)$/\1/')"
  PORT="${PORT:-9999}"
  echo "  探测 http://127.0.0.1:$PORT/health"
  curl -fsS --max-time 5 "http://127.0.0.1:$PORT/health" && ok "GoTrue /health 通过" || warn "health 未通过，检查容器日志"

  code_new="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
      -H "apikey: $NEW_ANON" -H "Authorization: Bearer $NEW_ANON" \
      "http://127.0.0.1:$PORT/settings" || true)"
  code_old="$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 \
      -H "apikey: $(sed -n 's/^VITE_SUPABASE_ANON_KEY="\(.*\)"$/\1/p' "$BACKUP_DIR/env.bak")" \
      "http://127.0.0.1:$PORT/settings" || true)"
  echo "  新 anon → HTTP $code_new （期望 200）"
  echo "  旧 anon → HTTP $code_old （期望 401，若仍 200 说明没换成功）"
  [ "$code_new" = "200" ] && ok "新令牌可用" || warn "新令牌未通过，先别继续"
else
  echo "  [dry] docker exec $CONTAINER printenv GOTRUE_JWT_SECRET"
  echo "  [dry] curl -H 'apikey: <NEW_ANON>' http://127.0.0.1:<port>/settings  → 期望 200"
  echo "  [dry] curl -H 'apikey: <OLD_ANON>' http://127.0.0.1:<port>/settings  → 期望 401"
fi

# ---------------------------------- 6. 回写仓库 .env（新令牌 + 去掉明文密钥）
say "6. 回写 .env：替换 anon / publishable，注释行改为不再内嵌密钥"
if [ "$DRY_RUN" = "0" ]; then
  cp "$ENV_FILE" "$BACKUP_DIR/env.before-write"
  # 6.1 替换两枚前端令牌
  sed -i -E "s|^VITE_SUPABASE_ANON_KEY=.*|VITE_SUPABASE_ANON_KEY=\"$NEW_ANON\"|" "$ENV_FILE"
  sed -i -E "s|^VITE_SUPABASE_PUBLISHABLE_KEY=.*|VITE_SUPABASE_PUBLISHABLE_KEY=\"$NEW_ANON\"|" "$ENV_FILE"
  # 6.2 把内嵌密钥的注释行改成指针（密钥从此只存在于服务器 /opt，不入库）
  if grep -q 'GOTRUE_JWT_SECRET=' "$ENV_FILE"; then
    sed -i -E 's|^#.*GOTRUE_JWT_SECRET=.*|# anon / publishable 必须用本地自签（secret 只存在于服务器 '"$BACKUP_DIR"'，不再写入本文件）|' "$ENV_FILE"
    ok "注释行已去除明文密钥"
  fi
  grep -n 'VITE_SUPABASE_ANON_KEY' "$ENV_FILE" | sed -E 's/(eyJ[A-Za-z0-9_-]{16})[A-Za-z0-9._-]+/\1…/g'
else
  echo "  [dry] sed 替换 VITE_SUPABASE_ANON_KEY / VITE_SUPABASE_PUBLISHABLE_KEY"
  echo "  [dry] 注释行 '# …GOTRUE_JWT_SECRET=…' → 改为不含密钥的指针说明"
fi

# ---------------------------------------------------------- 7. 后续动作清单
say "7. 还需你手工完成的收尾（本脚本不代做）"
cat <<EOF
  1) 重建前端并重新上传 CF Pages（Direct Upload，不经 CI）：
       npm run build && npx wrangler pages deploy dist
     注意 vite.config.ts 的 pin() 只读仓库 .env，构建机 .env 必须是刚写入的新值。
  2) 更新服务端引用点：任何 Edge Function / 后端脚本里的 service_role key
     换成 stdout 里那份新 SUPABASE_SERVICE_ROLE_KEY（脚本未自动改，避免误伤）。
  3) 公告维护窗口：全站用户需重新登录（旧 access/refresh 全部失效）。
  4) 记录轮换时间，作为"旧密钥已失效"的时间证据，配合 GitHub Support 工单。
  5) 备份目录 $( [ "$DRY_RUN" = "0" ] && echo "$BACKUP_DIR" || echo "/opt/zkzy-jwt-rotate-<ts>" ) 含新密钥，处置前勿入任何 git 仓库。

  ⚠️ 本脚本只管"止血"。仓库转 private / 处理 fork / filter-repo 见：
     docs/audit-2026-12-14/scripts/t0-purge-env.sh 与 99-summary.md §0 时序表
EOF

say "完成（DRY_RUN=$DRY_RUN）"
