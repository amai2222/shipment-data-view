// supabase/functions/username-login/index.ts
// 本地部署版（2026-12-14 重写）
//
// 设计要点：
//  1) 用户名 -> 邮箱的解析只在服务端发生，email 永不出现在任何响应里。
//     配套迁移 202612141600_revoke_login_email_lookup_from_anon.sql 已回收
//     anon 对 rpc/get_login_email_by_username 的执行权，
//     前端 src/contexts/AuthContext.tsx 也不再调用该 RPC（全仓 0 调用）。
//     两者合起来关闭「用户名 -> 邮箱」匿名枚举面。
//  2) 所有失败分支统一返回 401 { error: 'Invalid credentials' }：
//     不区分「用户不存在 / 已停用 / 密码错误」，避免账号存在性泄漏。
//  3) CORS 走 _shared/auth.ts 的白名单，不再写死 Access-Control-Allow-Origin: '*'。
//  4) 本函数在 policy.ts 的 PUBLIC_SLUGS 内（登录前置必须匿名可达），
//     限速由 server.ts 的入口闸门按 slug 施加：10 次 / 60 秒 / IP。

import { serve } from "https://deno.land/std@0.168.0/http/server.ts";
import { createClient } from "https://esm.sh/@supabase/supabase-js@2.50.5";
import { getCorsHeaders } from "../_shared/auth.ts";

function json(body: unknown, status: number, req: Request): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { ...getCorsHeaders(req), "Content-Type": "application/json" },
  });
}

/** 统一失败响应：任何"账号不存在 / 已停用 / 密码错"都长这样 */
const INVALID = { error: "Invalid credentials", code: "INVALID_CREDENTIALS" };

const handler = async (req: Request): Promise<Response> => {
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: getCorsHeaders(req) });
  }
  if (req.method !== "POST") {
    return json({ error: "Method not allowed" }, 405, req);
  }

  let username: unknown;
  let password: unknown;
  try {
    const body = await req.json();
    username = body?.username;
    password = body?.password;
  } catch {
    return json({ error: "Invalid JSON body" }, 400, req);
  }

  if (
    typeof username !== "string" || !username.trim() ||
    typeof password !== "string" || !password
  ) {
    return json({ error: "Missing username or password" }, 400, req);
  }

  const supabaseUrl = Deno.env.get("SUPABASE_URL");
  const serviceRole = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY");
  if (!supabaseUrl || !serviceRole) {
    return json({ error: "Service not configured" }, 500, req);
  }

  const admin = createClient(supabaseUrl, serviceRole, {
    auth: { autoRefreshToken: false, persistSession: false },
  });
  const uname = username.trim();

  try {
    // ---- 1. 服务端解析邮箱（不返回给客户端）----
    const { data: profile, error: profileError } = await admin
      .from("profiles")
      .select("email, is_active")
      .eq("username", uname)
      .maybeSingle();

    if (profileError) {
      console.error("username-login: profile lookup failed", profileError.message);
      return json({ error: "Login service unavailable" }, 503, req);
    }
    if (!profile?.email || profile.is_active === false) {
      return json(INVALID, 401, req);
    }

    // ---- 2. 服务端密码登录，签发本地 GoTrue 令牌 ----
    const { data: signInData, error: signInError } = await admin.auth.signInWithPassword({
      email: profile.email as string,
      password,
    });

    if (signInError || !signInData?.session) {
      // 只记状态码与消息；绝不落 email / username / password
      const status = (signInError as { status?: number } | null)?.status ?? "";
      console.warn("username-login: sign-in rejected", status, signInError?.message ?? "");
      return json(INVALID, 401, req);
    }

    // ---- 3. 只回令牌，不回身份信息 ----
    const { access_token, refresh_token, expires_in, token_type } = signInData.session;
    return json({ access_token, refresh_token, expires_in, token_type }, 200, req);
  } catch (e) {
    console.error("username-login error", (e as Error)?.message ?? String(e));
    return json({ error: "Unexpected error" }, 500, req);
  }
};

export default handler;

// 独立运行（本地 deno run --allow-all index.ts）时自起 HTTP 服务；
// 被 server.ts 以 import() 载入时 import.meta.main 为 false，不会重复监听。
if (import.meta.main) serve(handler);
