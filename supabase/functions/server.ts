// zkzy 物流 Edge Functions 本地运行时（Deno 原生）
// 2026-12-14 建立：31 个函数从 Supabase 云端迁到本地。
// 2026-12-14 二次改造：入口统一闸门（IP 限速 + 登录/角色校验）+ 统一 CORS 预检。
// 路由：/functions/v1/<slug>/... 或 /<slug>/... -> <FUNCTIONS_DIR>/<slug>/index.ts 的 default handler
import { guardRequest, clientIp } from './_shared/guard.ts'
import { getCorsHeaders } from './_shared/auth.ts'
import { policyFor } from './_shared/policy.ts'

const FUNCTIONS_DIR = Deno.env.get("FUNCTIONS_DIR") ?? "/opt/zkzy/edge-functions";
const PORT = Number(Deno.env.get("FUNCTIONS_PORT") ?? "9000");
const SLUG_RE = /^[a-z0-9][a-z0-9-]*$/;

function resolveSlug(pathname: string): string | null {
  const parts = pathname.split("/").filter(Boolean);
  const i = parts.indexOf("v1");
  const raw = i >= 0 ? parts[i + 1] : parts[0];
  if (!raw) return null;
  let slug: string;
  try {
    slug = decodeURIComponent(raw);
  } catch {
    return null;
  }
  return SLUG_RE.test(slug) && slug !== "main" ? slug : null;
}

Deno.serve({
  port: PORT,
  hostname: "127.0.0.1",
  onListen: ({ hostname, port }) => console.log(`[zkzy-functions] listening on http://${hostname}:${port}`),
}, async (req: Request) => {
  const url = new URL(req.url);
  const slug = resolveSlug(url.pathname);

  if (!slug) {
    return new Response(
      JSON.stringify({ error: "edge-runtime: missing or invalid function slug", path: url.pathname }),
      { status: 400, headers: { "content-type": "application/json" } },
    );
  }

  // ---- 统一 CORS 预检：仅白名单回显，非白名单不带 ACAO（浏览器侧拦截）----
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers: getCorsHeaders(req) });
  }

  // ---- 入口闸门：IP 限速 + 登录 / 角色 ----
  try {
    const denied = await guardRequest(req, policyFor(slug));
    if (denied) {
      // 只在拒绝时打日志（401/403/429），并带上还原出的客户端 IP。
      // 目的是让运维能直接判断限速桶是按真实 IP 分的，还是退化成了 unknown 全局桶。
      console.log(`[guard] ${slug} ${req.method} ip=${clientIp(req)} -> ${denied.status}`);
      return denied;
    }
  } catch (e) {
    const err = e as Error;
    console.error(`[guard] ${slug} guard failed:`, err?.stack ?? String(e));
    return new Response(
      JSON.stringify({ error: "鉴权服务暂不可用", code: "GUARD_ERROR" }),
      { status: 503, headers: { ...getCorsHeaders(req), "content-type": "application/json" } },
    );
  }

  const started = Date.now();
  try {
    const mod = await import(`file://${FUNCTIONS_DIR}/${slug}/index.ts`);
    const handler = (mod as Record<string, unknown>).default;
    if (typeof handler !== "function") {
      console.error(`[dispatch] ${slug}: no default export`);
      return new Response(
        JSON.stringify({ error: "no default handler", slug }),
        { status: 500, headers: { "content-type": "application/json" } },
      );
    }
    const res = await (handler as (r: Request) => Promise<Response>)(req);
    // ---- 出口统一 CORS：用白名单头覆盖函数内写死的 '*' ----
    const outHeaders = new Headers(res.headers);
    outHeaders.delete("Access-Control-Allow-Origin");
    outHeaders.delete("Access-Control-Allow-Headers");
    outHeaders.delete("Access-Control-Allow-Methods");
    outHeaders.delete("Access-Control-Allow-Credentials");
    for (const [k, v] of Object.entries(getCorsHeaders(req))) outHeaders.set(k, v);
    const out = new Response(res.body, {
      status: res.status,
      statusText: res.statusText,
      headers: outHeaders,
    });
    console.log(`[dispatch] ${slug} ${req.method} ${res.status} ${Date.now() - started}ms`);
    return out;
  } catch (e) {
    const err = e as Error;
    console.error(`[dispatch] ${slug} failed:`, err?.stack ?? String(e));
    return new Response(
      JSON.stringify({ error: err?.message ?? String(e), slug }),
      { status: 500, headers: { ...getCorsHeaders(req), "content-type": "application/json" } },
    );
  }
});
