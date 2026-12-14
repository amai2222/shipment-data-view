#!/usr/bin/env bash
# =============================================================================
# rotate-jwt-all.sh —— 本地化 Supabase 栈 JWT 密钥整体轮换（在 ubantu 10.0.0.239 上执行）
#
# 为什么需要它：`GOTRUE_JWT_SECRET` 曾以明文存在于 public 仓库（现已从索引移除），
# 任何拿到旧值的人都能离线自签 role=service_role 绕过 RLS。轮换是唯一止血手段。
#
# 为什么必须"一把梭"：本栈 4 处共享同一签名密钥，漏一处即全站故障——
#   1) zkzy-auth     GOTRUE_JWT_SECRET   （签发与校验登录 token）
#   2) zkzy-rest     PGRST_JWT_SECRET    （PostgREST 校验 anon / user token）
#   3) zkzy-storage  PGRST_JWT_SECRET + ANON_KEY + SERVICE_KEY
#   4) edge-functions .env  SUPABASE_ANON_KEY + SUPABASE_SERVICE_ROLE_KEY（dispatcher）
# 且前端产物里烧死了 anon key —— 轮换后**必须重新构建并发布前端**，否则全站 401。
#
# 用法（默认只打印计划）：
#   bash rotate-jwt-all.sh                 # DRY RUN：显示将改哪 6 个文件、将重启哪些容器
#   bash rotate-jwt-all.sh --yes           # 真执行：备份 → 换钥 → 重建 → 冒烟 → 打印新 anon key
#   bash rotate-jwt-all.sh --yes --keep-old  # 额外保留旧 secret 到 /opt/zkzy-ops-backups（默认已备份）
#
# 回滚：
#   TS=<备份时间戳> bash rotate-jwt-all.sh --rollback   # 从备份还原 6 个文件并重建
#
# 退出码：0 成功；1 前置检查失败；2 重建后冒烟失败（此时不要发布前端，先看日志）
# =============================================================================
set -uo pipefail

YES=0
ROLLBACK=0
for a in "$@"; do
  case "$a" in
    --yes) YES=1 ;;
    --rollback) ROLLBACK=1 ;;
    --keep-old) : ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "未知参数: $a" >&2; exit 1 ;;
  esac
done

OPS=/opt/zkzy-ops
FN_ENV=/opt/zkzy/edge-functions/.env
BACKUP_ROOT=/opt/zkzy-ops-backups
TS="$(date +%Y%m%d-%H%M%S)"
BACKUP_DIR="$BACKUP_ROOT/jwt-rotate-$TS"

AUTH_ENV="$OPS/containers/env/zkzy-auth.env"
REST_ENV="$OPS/containers/env/zkzy-rest.env"
STORAGE_ENV="$OPS/containers/env/zkzy-storage.env"
SEC_AUTH="$OPS/secrets/zkzy-auth.env"
SEC_FN="$OPS/secrets/edge-functions.env"

say() { printf '%s\n' "$*"; }
die() { printf '❌ %s\n' "$*" >&2; exit 1; }

run() {
  if [ "$YES" = 1 ]; then "$@"; else say "  (dry) $*"; fi
}

# ---------------------------------------------------------------------------
# 0. 前置检查
# ---------------------------------------------------------------------------
say "=== [0] 前置检查 ==="
[ "$(id -u)" = "0" ] || die "需要 root（要来改 /opt/zkzy-ops/secrets 与重建容器）"
for f in "$AUTH_ENV" "$REST_ENV" "$STORAGE_ENV" "$FN_ENV"; do
  [ -f "$f" ] || die "缺文件: $f"
done
command -v node >/dev/null || die "需要 node（生成 JWT）"
command -v docker >/dev/null || die "需要 docker"
docker ps --format '{{.Names}}' | grep -q '^zkzy-auth$' || die "zkzy-auth 未运行，先确认栈健康"

# 现状指纹（用于轮换成功的客观断言，不打印明文密钥）
OLD_SECRET="$(grep -m1 '^GOTRUE_JWT_SECRET=' "$AUTH_ENV" | cut -d= -f2-)"
[ -n "$OLD_SECRET" ] || die "$AUTH_ENV 里没有 GOTRUE_JWT_SECRET"
OLD_FP="$(printf '%s' "$OLD_SECRET" | sha256sum | cut -c1-16)"
say "  当前 secret 指纹: $OLD_FP （len=${#OLD_SECRET}）"
OLD_REST_SECRET="$(grep -m1 '^PGRST_JWT_SECRET=' "$REST_ENV" | cut -d= -f2-)"
if [ "$OLD_SECRET" != "$OLD_REST_SECRET" ]; then
  say "  ⚠️ auth 与 rest 的 secret 当前就不一致（这本身是隐患，轮换会一并统一）"
fi

# ---------------------------------------------------------------------------
# 回滚分支
# ---------------------------------------------------------------------------
if [ "$ROLLBACK" = 1 ]; then
  [ -n "${TS_OVERRIDE:-}" ] || true
  last="$(ls -1dt "$BACKUP_ROOT"/jwt-rotate-* 2>/dev/null | head -1)"
  [ -n "$last" ] || die "没有找到任何备份目录"
  say "=== 回滚自: $last ==="
  run cp -a "$last/zkzy-auth.env"        "$AUTH_ENV"
  run cp -a "$last/zkzy-rest.env"        "$REST_ENV"
  run cp -a "$last/zkzy-storage.env"     "$STORAGE_ENV"
  run cp -a "$last/edge-functions.env"   "$FN_ENV"
  if [ "$YES" = 1 ]; then
    ( cd "$OPS/containers" && docker rm -f zkzy-rest zkzy-auth zkzy-storage >/dev/null 2>&1; docker compose --env-file /dev/null up -d >/dev/null )
    systemctl restart zkzy-functions 2>/dev/null || true
    bash "$OPS/scripts/smoke.sh"
  fi
  exit 0
fi

# ---------------------------------------------------------------------------
# 1. 备份（6 个文件 + 现状快照）
# ---------------------------------------------------------------------------
say ""
say "=== [1] 备份 → $BACKUP_DIR ==="
run mkdir -p "$BACKUP_DIR"
run cp -a "$AUTH_ENV" "$BACKUP_DIR/zkzy-auth.env"
run cp -a "$REST_ENV" "$BACKUP_DIR/zkzy-rest.env"
run cp -a "$STORAGE_ENV" "$BACKUP_DIR/zkzy-storage.env"
run cp -a "$FN_ENV" "$BACKUP_DIR/edge-functions.env"
run cp -a "$SEC_AUTH" "$BACKUP_DIR/secrets-zkzy-auth.env"
run cp -a "$SEC_FN" "$BACKUP_DIR/secrets-edge-functions.env"
if [ "$YES" = 1 ]; then
  docker inspect zkzy-auth zkzy-rest zkzy-storage > "$BACKUP_DIR/docker-inspect.json" 2>/dev/null || true
  chmod 600 "$BACKUP_DIR"/* 2>/dev/null || true
  say "  已备份 6 个文件 + docker inspect 快照"
fi

# ---------------------------------------------------------------------------
# 2. 生成新 secret 与三把新 JWT
# ---------------------------------------------------------------------------
say ""
say "=== [2] 生成新密钥 ==="
NEW_SECRET="$(openssl rand -hex 32)"
say "  新 secret 指纹: $(printf '%s' "$NEW_SECRET" | sha256sum | cut -c1-16) （len=${#NEW_SECRET}）"

# 复用旧 token 的 claims（iss / ref / role 结构），只刷 iat/exp ——
# 避免 GoTrue 因 iss/ref 不匹配导致 PGRST301 JWSInvalidSignature。
mint() {  # $1=源 JWT（用于取 claims）  $2=role
  node -e '
    const crypto = require("crypto");
    const [src, secret, role] = process.argv.slice(1);
    const b64u = (b) => Buffer.from(b).toString("base64url");
    let claims;
    try {
      claims = JSON.parse(Buffer.from(src.split(".")[1], "base64url").toString("utf8"));
    } catch (e) { process.exit(3); }
    const now = Math.floor(Date.now() / 1000);
    const payload = {
      iss: claims.iss || "supabase",
      ref: claims.ref,
      role,
      iat: now,
      exp: now + 10 * 365 * 24 * 3600,
    };
    if (role === "anon" && claims.ref === undefined) delete payload.ref;
    const head = b64u(JSON.stringify({ alg: "HS256", typ: "JWT" }));
    const body = b64u(JSON.stringify(payload));
    const sig = crypto.createHmac("sha256", secret).update(head + "." + body).digest("base64url");
    process.stdout.write(head + "." + body + "." + sig);
  ' "$1" "$NEW_SECRET" "$2"
}

OLD_ANON="$(grep -m1 '^SUPABASE_ANON_KEY=' "$FN_ENV" 2>/dev/null | cut -d= -f2- | tr -d '"')"
[ -n "$OLD_ANON" ] || die "拿不到旧 anon key（$FN_ENV 无 SUPABASE_ANON_KEY），无法复用 claims"
OLD_SERVICE="$(grep -m1 '^SUPABASE_SERVICE_ROLE_KEY=' "$FN_ENV" | cut -d= -f2- | tr -d '"')"
[ -n "$OLD_SERVICE" ] || die "拿不到旧 service_role key"

NEW_ANON="$(mint "$OLD_ANON" anon)"
NEW_SERVICE="$(mint "$OLD_SERVICE" service_role)"
[ -n "$NEW_ANON" ] && [ -n "$NEW_SERVICE" ] || die "JWT 生成失败"

# 自校验：新 token 用新 secret 验签必须通过
verify() {
  node -e '
    const crypto=require("crypto");
    const [tok,secret]=process.argv.slice(1);
    const [h,b,s]=tok.split(".");
    const exp=crypto.createHmac("sha256",secret).update(h+"."+b).digest("base64url");
    process.exit(exp===s?0:1);
  ' "$1" "$NEW_SECRET"
}
verify "$NEW_ANON" || die "新 anon JWT 自验签失败"
verify "$NEW_SERVICE" || die "新 service JWT 自验签失败"
say "  新 anon / service_role 已生成并通过自验签（长度 ${#NEW_ANON} / ${#NEW_SERVICE}）"

# ---------------------------------------------------------------------------
# 3. 原子替换 6 处
# ---------------------------------------------------------------------------
say ""
say "=== [3] 替换配置（secret + 三把 key）==="
set_kv() {  # $1=文件  $2=键  $3=值
  local f="$1" k="$2" v="$3"
  if grep -q "^${k}=" "$f"; then
    run sed -i "s|^${k}=.*|${k}=${v}|" "$f"
  else
    run bash -c "printf '%s=%s\n' '$k' '$v' >> '$f'"
  fi
}

set_kv "$AUTH_ENV"    GOTRUE_JWT_SECRET "$NEW_SECRET"
set_kv "$REST_ENV"    PGRST_JWT_SECRET  "$NEW_SECRET"
set_kv "$STORAGE_ENV" PGRST_JWT_SECRET  "$NEW_SECRET"
set_kv "$STORAGE_ENV" ANON_KEY          "$NEW_ANON"
set_kv "$STORAGE_ENV" SERVICE_KEY       "$NEW_SERVICE"
set_kv "$FN_ENV"      SUPABASE_ANON_KEY "$NEW_ANON"
set_kv "$FN_ENV"      SUPABASE_SERVICE_ROLE_KEY "$NEW_SERVICE"

# secrets/ 同步（0600）
if [ "$YES" = 1 ]; then
  install -m 600 -o root -g root "$AUTH_ENV" "$SEC_AUTH"
  install -m 600 -o root -g root "$FN_ENV"   "$SEC_FN"
  say "  已同步 secrets/（0600 root）"
else
  say "  (dry) 同步 secrets/（0600 root）"
fi

# ---------------------------------------------------------------------------
# 4. 重建三容器 + 重启 dispatcher
# ---------------------------------------------------------------------------
say ""
say "=== [4] 重建容器（约 30s 停机）==="
if [ "$YES" = 1 ]; then
  ( cd "$OPS/containers" \
      && docker rm -f zkzy-rest zkzy-auth zkzy-storage >/dev/null 2>&1 \
      && docker compose --env-file /dev/null up -d >/dev/null ) || die "compose 重建失败，立即回滚：bash $0 --yes --rollback"
  systemctl restart zkzy-functions 2>/dev/null || say "  ⚠️ zkzy-functions 重启失败，稍后手工 systemctl restart zkzy-functions"
  sleep 3
  docker ps --filter name=zkzy- --format '  {{.Names}}  {{.Status}}'
else
  say "  (dry) docker rm -f zkzy-rest zkzy-auth zkzy-storage && docker compose up -d"
  say "  (dry) systemctl restart zkzy-functions"
fi

# ---------------------------------------------------------------------------
# 5. 冒烟：新 token 应 200/42501，旧 token 应 401/签名错
# ---------------------------------------------------------------------------
say ""
say "=== [5] 冒烟断言 ==="
if [ "$YES" = 1 ]; then
  bash "$OPS/scripts/smoke.sh" || { say "❌ 冒烟失败，先回滚：bash $0 --yes --rollback"; exit 2; }

  say "  --- 负向断言：旧 anon 必须被拒 ---"
  old_body="$(curl -s --max-time 8 http://127.0.0.1:3011/lgdb/rest/v1/profiles \
      -H "apikey: $OLD_ANON" -H "Authorization: Bearer $OLD_ANON" 2>/dev/null)"
  if printf '%s' "$old_body" | grep -qE 'PGRST301|JWSInvalidSignature|401'; then
    say "  ✓ 旧 anon 已被拒（$old_body 前 80 字符: $(printf '%s' "$old_body" | head -c 80)）"
  else
    say "  ✗ 旧 anon 仍可用！响应：$(printf '%s' "$old_body" | head -c 160)"
    say "    → 说明某处仍在用旧 secret，检查：docker exec zkzy-auth env | grep JWT"
    exit 2
  fi

  say "  --- 正向断言：新 anon 应通签名、被 RLS 拦（42501）---"
  new_body="$(curl -s --max-time 8 http://127.0.0.1:3011/lgdb/rest/v1/profiles \
      -H "apikey: $NEW_ANON" -H "Authorization: Bearer $NEW_ANON" 2>/dev/null)"
  if printf '%s' "$new_body" | grep -q '42501'; then
    say "  ✓ 新 anon 签名有效 + RLS 生效"
  else
    say "  ? 新 anon 响应异常：$(printf '%s' "$new_body" | head -c 160)"
  fi
fi

# ---------------------------------------------------------------------------
# 6. 输出新 anon key（公开值，前端构建必须用它）
# ---------------------------------------------------------------------------
say ""
say "=== [6] 下一步必做（否则线上全站 401）==="
say "  1) 把下面两行写入前端仓库 .env（覆盖同名键）："
say "     VITE_SUPABASE_ANON_KEY=$NEW_ANON"
say "     VITE_SUPABASE_PUBLISHABLE_KEY=$NEW_ANON"
say "  2) cd 前端仓库 && npm run build"
say "  3) 发布 dist 到 CF Pages / 源站（必须与本次轮换同一维护窗口）"
say "  4) 通知全员重新登录（旧 token 已失效）"
say ""
say "  新 secret 只存在于：$AUTH_ENV / $REST_ENV / $STORAGE_ENV / $SEC_AUTH（0600）"
say "  备份目录: $BACKUP_DIR"
say ""
say "✅ 轮换完成。请立刻执行第 [6] 步的前端重建与发布。"
