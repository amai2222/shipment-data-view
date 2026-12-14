#!/usr/bin/env node
/**
 * mint-local-keys.mjs — 用指定 HS256 secret 重新签出本地 Supabase 兼容层所需令牌。
 *
 * 背景（见 docs/audit-2026-12-14/02-security.md P0-1）：
 *   .env:3 注释行明文写入了 GOTRUE_JWT_SECRET，且仓库为 public，
 *   该密钥已公网可匿名下载，必须轮换。轮换后 anon / publishable / service_role
 *   三枚令牌全部失效，需用新 secret 重签并同步到 .env（vite.config.ts 的 pin() 只读仓库 .env）。
 *
 * 用法：
 *   node mint-local-keys.mjs --secret <NEW_SECRET> [--template <.env 路径>] [--role-map anon=anon]
 *   node mint-local-keys.mjs --print-payload        # 只打印现有 anon 令牌的 payload，不签任何东西
 *
 * 输出：三行 KEY=VALUE，可直接 eval 或写入 .env
 *   VITE_SUPABASE_ANON_KEY="..."
 *   VITE_SUPABASE_PUBLISHABLE_KEY="..."
 *   SUPABASE_SERVICE_ROLE_KEY="..."
 *
 * 设计要点：
 *   - 复用现有 anon 令牌的 payload 字段（iss/ref/role/…），只刷新 iat/exp，
 *     避免 GoTrue 对 iss / ref / aud 的隐式校验造成 PGRST301 JWSInvalidSignature。
 *   - 只用 node 内置 crypto，无第三方依赖。
 *   - service_role 令牌默认不写入 .env（前端绝不能打包进去），只打印到 stdout，
 *     供服务端 / Edge Function 的 secrets 使用。
 */

import { createHmac } from "node:crypto";
import { readFileSync, existsSync } from "node:fs";

const args = process.argv.slice(2);
const getArg = (name, fallback = null) => {
  const i = args.indexOf(name);
  return i >= 0 && args[i + 1] ? args[i + 1] : fallback;
};

const ENV_PATH = getArg("--template", ".env");
const TEN_YEARS = 60 * 60 * 24 * 365 * 10;

const b64url = (buf) =>
  Buffer.from(buf)
    .toString("base64")
    .replace(/\+/g, "-")
    .replace(/\//g, "_")
    .replace(/=+$/, "");

function decodePayload(jwt) {
  const parts = jwt.split(".");
  if (parts.length !== 3) throw new Error("不是三段式 JWT");
  return JSON.parse(Buffer.from(parts[1], "base64url").toString("utf8"));
}

function sign(payload, secret) {
  const header = { alg: "HS256", typ: "JWT" };
  const h = b64url(JSON.stringify(header));
  const p = b64url(JSON.stringify(payload));
  const sig = b64url(createHmac("sha256", secret).update(`${h}.${p}`).digest());
  return `${h}.${p}.${sig}`;
}

/** 从 .env 文本里取某个键的值（支持带引号 / 不带引号） */
function readEnvKey(text, key) {
  const m = text.match(new RegExp(`^${key}\\s*=\\s*"?([^"\\n\\r]+)"?`, "m"));
  return m ? m[1].trim() : null;
}

if (!existsSync(ENV_PATH)) {
  console.error(`[mint] 找不到 ${ENV_PATH}，用 --template 指定`);
  process.exit(2);
}

const envText = readFileSync(ENV_PATH, "utf8");
const oldAnon = readEnvKey(envText, "VITE_SUPABASE_ANON_KEY");

if (args.includes("--print-payload")) {
  if (!oldAnon) {
    console.error("[mint] .env 里没有 VITE_SUPABASE_ANON_KEY");
    process.exit(2);
  }
  console.log(JSON.stringify(decodePayload(oldAnon), null, 2));
  process.exit(0);
}

const secret = getArg("--secret");
if (!secret) {
  console.error("[mint] 必须提供 --secret <NEW_SECRET>（或先 --print-payload 看一下现有 claims）");
  process.exit(2);
}
if (secret.length < 32) {
  console.warn(`[mint] ⚠️ secret 长度 ${secret.length} < 32，建议 openssl rand -hex 32（64 字符）`);
}

// 以现有 anon 令牌为模板，保留全部自定义 claims
let template = {};
if (oldAnon) {
  try {
    template = decodePayload(oldAnon);
  } catch (e) {
    console.warn(`[mint] ⚠️ 旧 anon 令牌无法解析（${e.message}），退回默认 claims`);
  }
}

const now = Math.floor(Date.now() / 1000);
const base = {
  iss: "supabase",
  ref: "zkzylocal",
  ...template,
};
delete base.exp;
delete base.iat;

const mk = (role) => sign({ ...base, role, iat: now, exp: now + TEN_YEARS }, secret);

const anon = mk("anon");
const service = mk("service_role");

console.log(`VITE_SUPABASE_ANON_KEY="${anon}"`);
console.log(`VITE_SUPABASE_PUBLISHABLE_KEY="${anon}"`);
console.log(`SUPABASE_SERVICE_ROLE_KEY="${service}"`);

console.error(`[mint] iat=${now} exp=${now + TEN_YEARS}（十年） template_claims=${Object.keys(base).join(",")}`);
console.error("[mint] ⚠️ service_role 令牌只用于服务端 secrets，切勿写入 VITE_* 前缀变量或提交入库");
