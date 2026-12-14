#!/usr/bin/env bash
# 验收 profiles 行级收窄：driver / partner / fleet_manager 只能读本人行，名录视图仍可读全量
set -uo pipefail
ENVF=/opt/zkzy/edge-functions/.env
SR=$(grep -E '^SUPABASE_SERVICE_ROLE_KEY=' "$ENVF" | cut -d= -f2-)
ANON=$(grep -E '^SUPABASE_ANON_KEY=' "$ENVF" | cut -d= -f2-)
AUTH=http://127.0.0.1:3011/lgdb/auth/v1
REST=http://127.0.0.1:3011/lgdb/rest/v1
FN=http://127.0.0.1:9000
PSQL="docker exec -i vbet-pg psql -U postgres -d zkzylogistics -t -A"
PASS='Probe#2026zkzy'

say(){ printf '%-46s %s\n' "$1" "$2"; }

mkuser(){ # $1=username $2=role -> 输出 uid
  local u="$1" r="$2" email="$1@zkzy.local" resp uid
  resp=$(curl -s -m 20 -X POST "$AUTH/admin/users" \
    -H "apikey: $SR" -H "Authorization: Bearer $SR" -H 'Content-Type: application/json' \
    -d "{\"email\":\"$email\",\"password\":\"$PASS\",\"email_confirm\":true,\"app_metadata\":{\"role\":\"$r\"}}")
  uid=$(printf '%s' "$resp" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).id||"")}catch{console.log("")}})')
  [ -z "$uid" ] && { echo "ERR_CREATE:$resp" >&2; return 1; }
  printf "insert into public.profiles(id,email,username,is_active,role,full_name) values ('%s','%s','%s',true,'%s','probe %s') on conflict (id) do update set role=excluded.role, is_active=true, username=excluded.username;\n" \
    "$uid" "$email" "$u" "$r" "$r" | $PSQL -q -f - >/dev/null 2>&1
  echo "$uid"
}

login(){ # $1=username -> access_token
  curl -s -m 20 -X POST "$FN/username-login" -H "apikey: $ANON" -H 'Content-Type: application/json' \
    -d "{\"username\":\"$1\",\"password\":\"$PASS\"}" \
  | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).access_token||"")}catch{console.log("")}})'
}

q(){ # $1=token $2=path -> "code|body"
  local out code body
  out=$(curl -s -m 20 -w '\nHTTP:%{http_code}' "$REST/$2" -H "apikey: $ANON" -H "Authorization: Bearer $1")
  code=$(printf '%s' "$out" | tail -1 | cut -d: -f2)
  body=$(printf '%s' "$out" | sed '$d')
  printf '%s|%s' "$code" "$body"
}

rows(){ printf '%s' "$1" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(Array.isArray(j)?j.length:("ERR:"+s.slice(0,120)))}catch{console.log("ERR:"+s.slice(0,120))}})'; }

TOTAL=$($PSQL -c "select count(*) from public.profiles;" | tr -d ' \r\n')
say "profiles 总行数" "$TOTAL"

for spec in "probe_driver:driver" "probe_partner:partner" "probe_fleet:fleet_manager" "probe_admin:admin"; do
  U=${spec%%:*}; R=${spec##*:}
  UID_=$(mkuser "$U" "$R") || { say "[$R] 建号" "FAIL"; continue; }
  TOK=$(login "$U")
  if [ -z "$TOK" ]; then say "[$R] 登录" "FAIL 无令牌"; continue; fi

  R1=$(q "$TOK" "profiles?select=id,email,username&limit=100")
  R2=$(q "$TOK" "profiles_directory?select=id,full_name&limit=100")
  R3=$(q "$TOK" "profiles?select=role&limit=100")
  N1=$(rows "$(printf '%s' "$R1" | cut -d'|' -f2-)")
  N2=$(rows "$(printf '%s' "$R2" | cut -d'|' -f2-)")
  N3=$(rows "$(printf '%s' "$R3" | cut -d'|' -f2-)")
  C1=$(printf '%s' "$R1" | cut -d'|' -f1)
  C2=$(printf '%s' "$R2" | cut -d'|' -f1)

  case "$R" in
    admin) EXP=1;;  # admin 应看到全量
    *)     EXP=$TOTAL;;
  esac

  if [ "$R" = "admin" ]; then
    ok=OK; [ "$N1" -ge "$TOTAL" ] 2>/dev/null || ok="FAIL 期望 >= $TOTAL 行 实得 $N1"
  else
    ok=OK; [ "$N1" = "1" ] || ok="FAIL 期望 1 行 实得 $N1"
  fi

  printf '%-14s %-14s profiles直读:%s(HTTP %s, %s行) 名录视图:%s行  role列:%s行  %s\n' \
    "$U" "$R" "$ok" "$C1" "$N1" "$N2" "$N3" "$( [ "$N2" -ge 10 ] 2>/dev/null && echo "名录OK" || echo "名录FAIL")"

  # 清理
  printf "delete from public.profiles where id='%s';\n" "$UID_" | $PSQL -q -f - >/dev/null 2>&1
  curl -s -m 20 -X DELETE "$AUTH/admin/users/$UID_" -H "apikey: $SR" -H "Authorization: Bearer $SR" >/dev/null
done

echo "--- 残留检查 ---"
say "临时账号残留" "$($PSQL -c "select count(*) from public.profiles where username like 'probe_%';" | tr -d ' \r\n')"
