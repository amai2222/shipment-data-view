#!/usr/bin/env bash
# ============================================================================
# check-migration-replay.sh —— 迁移链空库重放自检
#
# 目的：验证 supabase/migrations/*.sql 能在一个「空库」上按文件名顺序全部执行
#       成功。凡是依赖「线上库当前状态」的迁移（pg_get_functiondef + EXECUTE
#       运行时自改写、ALTER 已存在的函数、CONCURRENTLY 等）都会在这里暴露。
#
# 用法：
#   bash scripts/check-migration-replay.sh            # 全量重放
#   REPLAY_FROM=20261201 bash scripts/check-migration-replay.sh   # 从某前缀开始
#   KEEP=1 bash scripts/check-migration-replay.sh     # 失败后保留容器排查
#
# 依赖：docker（镜像 postgres:17）。没有 docker 时脚本直接报错退出 2。
#
# 说明：
#   · 只重放 supabase/migrations/ 根目录下的 *.sql，backup/ 子目录不参与
#     （其中的 20251110_* 备份脚本、rollback_* 属于人工回滚用材料）。
#   · 每个文件单独用 psql -v ON_ERROR_STOP=1 -f 执行，遇错立即停止，
#     打印「失败文件名 + psql 原始错误（含行号）」。
#   · 由于迁移里大量使用 auth.uid() / auth.jwt() / anon/authenticated 角色，
#     重放前先执行一段 Supabase 环境桩（见 bootstrap_supabase_stub）。
# ============================================================================
set -uo pipefail

MIG_DIR="${MIG_DIR:-supabase/migrations}"
CONTAINER="${CONTAINER:-wbdv-migration-replay}"
PORT="${PORT:-55432}"
PGPASSWORD_LOCAL="replay_only"
IMAGE="${IMAGE:-postgres:17}"
REPLAY_FROM="${REPLAY_FROM:-}"
KEEP="${KEEP:-0}"

command -v docker >/dev/null 2>&1 || {
  echo "[FATAL] 未找到 docker，无法启动临时 PostgreSQL。未做重放验证。" >&2
  exit 2
}
[ -d "$MIG_DIR" ] || { echo "[FATAL] 目录不存在: $MIG_DIR" >&2; exit 2; }

cleanup() {
  if [ "$KEEP" = "1" ]; then
    echo "[INFO] KEEP=1，保留容器 $CONTAINER（端口 $PORT），请自行 docker rm -f $CONTAINER"
    return
  fi
  docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
}
trap cleanup EXIT

docker rm -f "$CONTAINER" >/dev/null 2>&1 || true
echo "[1/4] 启动临时 PostgreSQL：$IMAGE (127.0.0.1:$PORT)"
docker run -d --name "$CONTAINER" \
  -e POSTGRES_PASSWORD="$PGPASSWORD_LOCAL" \
  -e POSTGRES_DB=replay \
  -p "127.0.0.1:${PORT}:5432" \
  --tmpfs /var/lib/postgresql/data \
  "$IMAGE" >/dev/null || { echo "[FATAL] docker run 失败" >&2; exit 2; }

echo "[2/4] 等待数据库就绪"
for i in $(seq 1 60); do
  if docker exec -e PGPASSWORD="$PGPASSWORD_LOCAL" "$CONTAINER" \
       psql -h 127.0.0.1 -U postgres -d replay -Atqc 'select 1' >/dev/null 2>&1; then
    break
  fi
  [ "$i" = "60" ] && { echo "[FATAL] 数据库 60s 内未就绪" >&2; exit 2; }
  sleep 1
done

PSQL=(docker exec -i -e PGPASSWORD="$PGPASSWORD_LOCAL" "$CONTAINER"
      psql -h 127.0.0.1 -U postgres -d replay -v ON_ERROR_STOP=1 -X -q)

bootstrap_supabase_stub() {
  "${PSQL[@]}" -v ON_ERROR_STOP=1 <<'SQL'
-- Supabase 环境桩：只补迁移会引用到的平台对象，不模拟业务表
DO $$ BEGIN
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='anon') THEN CREATE ROLE anon NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticated') THEN CREATE ROLE authenticated NOLOGIN; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='service_role') THEN CREATE ROLE service_role NOLOGIN BYPASSRLS; END IF;
  IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname='authenticator') THEN CREATE ROLE authenticator LOGIN NOINHERIT; END IF;
END $$;
CREATE SCHEMA IF NOT EXISTS auth;
CREATE OR REPLACE FUNCTION auth.uid() RETURNS uuid LANGUAGE sql STABLE AS $f$
  SELECT NULLIF(current_setting('request.jwt.claim.sub', true), '')::uuid;
$f$;
CREATE OR REPLACE FUNCTION auth.role() RETURNS text LANGUAGE sql STABLE AS $f$
  SELECT NULLIF(current_setting('request.jwt.claim.role', true), '')::text;
$f$;
CREATE OR REPLACE FUNCTION auth.jwt() RETURNS jsonb LANGUAGE sql STABLE AS $f$
  SELECT COALESCE(NULLIF(current_setting('request.jwt.claims', true), '')::jsonb, '{}'::jsonb);
$f$;
CREATE TABLE IF NOT EXISTS auth.users (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  email text, raw_user_meta_data jsonb DEFAULT '{}'::jsonb,
  created_at timestamptz DEFAULT now()
);
CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS "uuid-ossp";
CREATE EXTENSION IF NOT EXISTS pg_trgm;
GRANT USAGE ON SCHEMA auth TO anon, authenticated, service_role;
SQL
}

echo "[3/4] 创建 Supabase 环境桩（auth schema / 角色 / 扩展）"
bootstrap_supabase_stub || { echo "[FATAL] 环境桩创建失败" >&2; exit 2; }

mapfile -t FILES < <(find "$MIG_DIR" -maxdepth 1 -type f -name '*.sql' -printf '%f\n' | LC_ALL=C sort)
TOTAL=${#FILES[@]}
echo "[4/4] 按文件名顺序重放 $TOTAL 个迁移"
[ "$TOTAL" -eq 0 ] && { echo "[FATAL] $MIG_DIR 下没有 .sql" >&2; exit 2; }

n=0
for f in "${FILES[@]}"; do
  if [ -n "$REPLAY_FROM" ] && [[ "$f" < "$REPLAY_FROM" ]]; then
    continue
  fi
  n=$((n+1))
  printf '  [%3d] %s ... ' "$n" "$f"
  if docker exec -i -e PGPASSWORD="$PGPASSWORD_LOCAL" "$CONTAINER" \
       psql -h 127.0.0.1 -U postgres -d replay -v ON_ERROR_STOP=1 -X -q \
       < "$MIG_DIR/$f" >/tmp/wbdv-replay.log 2>&1; then
    echo "OK"
  else
    echo "FAILED"
    echo "-------------------------------------------------------------"
    echo "失败迁移: $MIG_DIR/$f"
    sed -n '1,40p' /tmp/wbdv-replay.log
    echo "-------------------------------------------------------------"
    exit 1
  fi
done

echo "全部 $n 个迁移重放成功（空库 → 顺序执行，无错误）"
