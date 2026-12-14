#!/usr/bin/env bash
# 端到端登录验证：临时账号 -> username-login -> 令牌可用 -> 清理
set -uo pipefail
ENVF=/opt/zkzy/edge-functions/.env
SR=$(grep -E '^SUPABASE_SERVICE_ROLE_KEY=' "$ENVF" | cut -d= -f2-)
ANON=$(grep -E '^SUPABASE_ANON_KEY=' "$ENVF" | cut -d= -f2-)
AUTH=http://127.0.0.1:3011/lgdb/auth/v1
REST=http://127.0.0.1:3011/lgdb/rest/v1
FN=http://127.0.0.1:9000
PSQL="docker exec -i vbet-pg psql -U postgres -d zkzylogistics"
EMAIL=sec.probe@zkzy.local
UNAME=sec_probe_tmp
PASS='Probe#2026zkzy'

say(){ printf '%-40s %s\n' "$1" "$2"; }

# ---------- 1. 建 auth 用户 ----------
RESP=$(curl -s -m 20 -X POST "$AUTH/admin/users" \
  -H "apikey: $SR" -H "Authorization: Bearer $SR" -H 'Content-Type: application/json' \
  -d "{\"email\":\"$EMAIL\",\"password\":\"$PASS\",\"email_confirm\":true,\"app_metadata\":{\"role\":\"driver\"}}")
UID_=$(printf '%s' "$RESP" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{const j=JSON.parse(s);console.log(j.id||("ERR:"+s.slice(0,200)))}catch{console.log("ERR:"+s.slice(0,200))}})')
say "[1] auth 用户" "$UID_"
case "$UID_" in ERR:*) echo "终止"; exit 1;; esac
echo "$UID_" > /tmp/sec_probe_uid

# ---------- 2. 建 profiles 行 ----------
SQL="insert into public.profiles(id,email,username,is_active,role,full_name)
     values ('$UID_','$EMAIL','$UNAME',true,'driver','sec probe')
     on conflict (id) do update set username=excluded.username, email=excluded.email, is_active=true;"
printf '%s\n' "$SQL" | $PSQL -q -f - 2>&1 | tail -2
say "[2] profiles 行" "$($PSQL -t -A -c "select id||' '||username||' active='||is_active from public.profiles where username='$UNAME';")"

# ---------- 3. 正确密码登录 ----------
BODY=$(curl -s -m 20 -w '\nHTTP:%{http_code}' -X POST "$FN/username-login" \
  -H "apikey: $ANON" -H 'Content-Type: application/json' \
  -d "{\"username\":\"$UNAME\",\"password\":\"$PASS\"}")
CODE=$(printf '%s' "$BODY" | tail -1 | cut -d: -f2)
JSON=$(printf '%s' "$BODY" | sed '$d')
AT=$(printf '%s' "$JSON" | node -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{try{console.log(JSON.parse(s).access_token||"")}catch{console.log("")}})')
say "[3] 正确密码登录" "HTTP=$CODE token=${AT:0:24}… len=${#AT}"
printf '%s' "$JSON" | grep -qi 'email' && say "    !!! 响应含 email 字段" "FAIL" || say "    响应不含 email 字段" "OK"

# ---------- 4. 令牌是否被本地 PostgREST 接受 ----------
if [ -n "$AT" ]; then
  C4=$(curl -s -m 15 -o /tmp/sec_probe_me.json -w '%{http_code}' "$REST/profiles?select=id,username,role" \
        -H "apikey: $ANON" -H "Authorization: Bearer $AT")
  say "[4] 令牌访问 PostgREST" "HTTP=$C4 $(head -c 110 /tmp/sec_probe_me.json)"
  # 令牌对 Edge Function 闸门是否有效（非匿名 slug）
  C5=$(curl -s -m 15 -o /tmp/sec_probe_fn.json -w '%{http_code}' -X POST "$FN/baidu-map-key" \
        -H "apikey: $ANON" -H "Authorization: Bearer $AT" -H 'Content-Type: application/json' -d '{}')
  say "[5] 令牌过闸门(baidu-map-key)" "HTTP=$C5 $(head -c 110 /tmp/sec_probe_fn.json)"
  # 普通角色(driver)访问管理类函数 -> 必须 403
  C6=$(curl -s -m 15 -o /tmp/sec_probe_admin.json -w '%{http_code}' -X POST "$FN/create-user" \
        -H "apikey: $ANON" -H "Authorization: Bearer $AT" -H 'Content-Type: application/json' -d '{}')
  say "[6] driver 调 create-user" "HTTP=$C6 $(head -c 110 /tmp/sec_probe_admin.json)"
fi

# ---------- 5. 错误密码 / 停用账号 ----------
C7=$(curl -s -m 15 -o /tmp/sec_probe_bad.json -w '%{http_code}' -X POST "$FN/username-login" \
      -H "apikey: $ANON" -H 'Content-Type: application/json' \
      -d "{\"username\":\"$UNAME\",\"password\":\"wrong-pass\"}")
say "[7] 错误密码" "HTTP=$C7 $(cat /tmp/sec_probe_bad.json)"

$PSQL -q -c "update public.profiles set is_active=false where username='$UNAME';" >/dev/null 2>&1
C8=$(curl -s -m 15 -o /tmp/sec_probe_off.json -w '%{http_code}' -X POST "$FN/username-login" \
      -H "apikey: $ANON" -H 'Content-Type: application/json' \
      -d "{\"username\":\"$UNAME\",\"password\":\"$PASS\"}")
say "[8] 停用账号 + 正确密码" "HTTP=$C8 $(cat /tmp/sec_probe_off.json)"

# ---------- 6. 清理 ----------
$PSQL -q -c "delete from public.profiles where id='$UID_';" >/dev/null 2>&1
C9=$(curl -s -m 20 -o /dev/null -w '%{http_code}' -X DELETE "$AUTH/admin/users/$UID_" \
      -H "apikey: $SR" -H "Authorization: Bearer $SR")
LEFT=$($PSQL -t -A -c "select count(*) from public.profiles where username='$UNAME';")
say "[9] 清理" "del_user=$C9 残留 profiles=$LEFT"
rm -f /tmp/sec_probe_uid /tmp/sec_probe_*.json
