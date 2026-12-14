# 02 · 安全与权限审计报告

- 审计对象：`/e/shipment-data-view`（物流追踪系统）
- 审计角色：安全与权限审计官（只读）
- 审计日期：2026-12-14
- 审计约束：不修改代码、不做 git 写操作、不向生产库 `pg.325218.xyz` 发任何写请求、不做口令爆破。凡未能通过代码/迁移直接证明的结论，均标注 `[未验证]`。
- 证据基线：`supabase/functions/*/index.ts`（27 个有代码函数 + 2 个空目录）、`supabase/config.toml`、`supabase/migrations/`（294 个文件）、`.env*`、`.gitignore`、`src/`、`docs/`。

> 与任务原文的差异说明：函数目录共 30 个，其中 `delete-user-v2/`、`sync-vehicle-id/` 为空目录（无 `index.ts`），实际可审代码函数 **27** 个。下表按 27 个逐一给出。

---

## 一、结论摘要

| 级别 | 数量 | 说明 |
| --- | --- | --- |
| P0 | 5 | 可直接导致数据销毁、权限提升、财务状态被篡改或密钥泄露 |
| P1 | 7 | 未授权可触发的敏感能力、内部横向越权、批量撞号 |
| P2 | 6 | 加固项与信息暴露面 |
| 合计 | 18 | |

**最严重 5 条（按可利用性排序）**

1. **GoTrue 签名密钥明文入公网仓库（已离线验签实测 + 已确认公开可下载）** — `.env:3` 注释行明文 `GOTRUE_JWT_SECRET=zkzy-local-jwt-secret-<REDACTED-39char>-...`，用其对 `.env:5` 的 anon JWT 做 HMAC-SHA256 **验签匹配**（密钥 39 字符，令牌 2025→2035 十年有效）；`.env`/`.env.local`/`.env.bak-20261206` 均被 git 跟踪并已推送至 `https://github.com/amai2222/shipment-data-view`（**public**，`forks_count:1`，fork `xubillde/...`），`origin/main` HEAD 的 `.env` blob 与本地同 hash、**匿名 `curl raw.githubusercontent.com/.../.env` 实测 `HTTP 200 / 1647 B`** → **任何人无需凭证即可下载密钥**。持有密钥可自签 `role=service_role` 令牌绕过 RLS（标 `[推定]`，未对生产验证）；即使该项不成立，自签 `role=authenticated`+任意 `sub` 也可绕开登录/口令冒充任一员工。三文件**不含** service_role key 与 corp secret。`.gitignore:13-15` 用 `!.env`/`!.env.local` 反向放行。
2. **`delete-user` 无任何身份校验 + service_role 删库** — `supabase/functions/delete-user/index.ts:18-27` 用 `SUPABASE_SERVICE_ROLE_KEY` 建客户端，函数体内**无 `getUser()`、无角色判断**，直接 `req.json()` 取 `userId` 执行删除/迁移；`:71` 还硬编码 `admin@example.com` 作为数据接管人。任何能访问该函数端点者（网关默认 `verify_jwt=true` 时=任意登录账号）可删除任意用户。
3. **`work-wechat-approval` 回调分支无签名校验** — `index.ts:82-85` 当 `action === 'callback'` 时直接改用 service_role 客户端，`:214-228` 按请求体 `sp_no` + `approve_status` 改写 `payment_requests.status`，**未校验企业微信 `msg_signature`/`timestamp`/`nonce`**，且 `config.toml:10` 该函数 `verify_jwt=false`。外部可伪造回调把任意付款单置为 `approved`。
4. **`sync-menu-permissions` 无鉴权重写权限模板** — `index.ts:16-24` service_role 客户端，`:41/:58` 直接 `update/upsert role_permission_templates`（含 admin 角色模板）。无任何身份校验，等于公开的“权限配置写入接口”，是提权链的一环。
5. **`bulk-link-logistics` 无鉴权批量写业务表** — `index.ts:24` service_role，`:34/:47/:67` 批量写 `scale_records`、`logistics_records`。可被匿名/任意账号批量污染磅单与物流记录（财务对账数据源）。

---

## 二、攻击面矩阵

| 层 | 入口 | 鉴权机制 | 实际强度 | 主要风险 |
| --- | --- | --- | --- | --- |
| 网关 | `/functions/v1/*` Edge Functions | `config.toml` 的 `verify_jwt`（默认 true） | 仅 4 个函数显式 false（`username-login`、`work-wechat-auth`、`work-wechat-approval`、`process-vehicles-batch-parallel`），其余依赖默认 true | verify_jwt 只验“令牌有效”，**不验角色**；函数内若不校验即等于任意登录账号可调用 |
| 函数内 | 27 个 index.ts | `auth.getUser()` / service_role | 12 个完全无鉴权；13 个仅认证不鉴权；仅 `admin-reset-password`、`create-user`、`update-user`、`update-user-password`、`export-excel` 有角色/权限判定 | 见第四节逐函数表 |
| REST | `/rest/v1/*` PostgREST | RLS + GRANT | G2 迁移已 `REVOKE ALL ... FROM anon, PUBLIC`（表/序列/函数）并改默认权限；G3 仅放行 `get_login_email_by_username(text)` 给 anon | anon 直读敏感表**已被封堵**（迁移后）；但 authenticated 侧仍宽 |
| RPC | `/rest/v1/rpc/*` | SECURITY DEFINER + GRANT | 214 个函数补 `search_path`；407 个 SECURITY DEFINER 已 `REVOKE FROM PUBLIC, anon` | **77 个最新定义仍无 `has_function_permission`/`is_admin()`/`auth.uid()` 守卫**，对 authenticated 可执行 → 内部横向越权 |
| Auth | `/auth/v1/*` GoTrue | 本地 GoTrue + `GOTRUE_JWT_SECRET` | **签名密钥明文写在 `.env:3`，已推送到 public GitHub 仓库（`forks_count:1`）** | **已实证**：该密钥对 `.env` 内 anon key 验签 `PASS`，并可成功自签 `{"role":"service_role"}` 令牌（204 B，签名自洽 `PASS`）；**该令牌被生产 PostgREST 按 bypassrls 放行仍为 `[推定]`**（未对生产发请求）。即便不成立，自签 `role=authenticated`+任意 `sub` 亦可冒充任一员工，绕开登录与口令 |
| Storage | Supabase Storage | bucket policy | migrations 中**无** `storage.buckets` 插入、**无** `storage.objects` 策略；代码未见 `getPublicUrl` | 发票回单/证件照是否公开可读 `[未验证]`（需 Dashboard 核查 bucket public 标记） |
| 第三方 | 七牛 / 第三方车辆平台 / 高德 | 函数代理 | `qiniu-upload`、`add-vehicle`、`vehicle-tracking`、`get-tracking-token` 无鉴权 | 平台账号被白嫖、车辆轨迹泄露 |

---

## 三、缺陷清单

### P0（5）

#### P0-1 签名密钥明文入**公网仓库**（可伪造 service_role JWT）
- 位置：`.env:3`（注释行明文 `GOTRUE_JWT_SECRET=zkzy-local-jwt-secret-<REDACTED-39char>`）；`.env`、`.env.local`、`.env.bak-20261206` 被 git 跟踪；`.gitignore:13-15` 反向放行（`*.local` → `!.env.local`、`!.env`）
- 证据：`git ls-files --error-unmatch .env .env.local .env.bak-20261206` 三者全部命中。引入提交：`6af43d0f`（自动提交，仅 `.env.bak-20261206`）、`1269a988`（`.env` + `.env.local` + 登录链路代码）。内容核对：三文件仅 `VITE_*` 前缀键（键数 9 / 5 / 6），**无 `SUPABASE_SERVICE_ROLE_KEY`、无企业微信 corp secret**；`GOTRUE_JWT_SECRET` 全仓仅出现在 `.env:3` 一处。
- **公开暴露已实测**（本次新增，决定性证据）：
  - 远端唯一但**公开 2 个分支**：`git remote -v` → `origin https://github.com/amai2222/shipment-data-view.git`（无其他 remote、无 `url.*` 改写、无镜像配置）；匿名 `git ls-remote --heads` 返回 `0bc0f3f5 refs/heads/main` 与 `62a7620c refs/heads/mobile/mobile-scale-records`（后者不在本地 push 记录中，仍公网可读）。
  - 仓库**公开**：`GET https://api.github.com/repos/amai2222/shipment-data-view`（未认证只读）返回 `"private": false`、`"visibility": "public"`、`"fork": false`、`"allow_forking": true`、`"forks_count": 1`、`"network_count": 1`、`size: 13062`、`pushed_at: 2026-12-13T22:29:55Z`。
  - **存在 1 个公开 fork**：`xubillde/shipment-data-view`（`private:false`、`fork:true`、`created_at 2026-10-13T14:24:09Z`、`pushed_at 2026-10-01T18:46:29Z`）。
  - **匿名直取已实测**：`curl -s -o /dev/null -w "%{http_code} %{size_download}" https://raw.githubusercontent.com/amai2222/shipment-data-view/main/.env` → **`HTTP=200 bytes=1647`**（0.23s，无任何凭证），即完整 `.env` 公网可下载。
  - **HEAD 即含密钥**：`origin/main` 树内 `.env` 的 blob = `adcd8bf22b0741dd367cfdd38b8d25ebe4469931`（1647 B），与本地 `.env` 的 `git hash-object` **完全一致**，且该 blob 内 `GOTRUE_JWT_SECRET` 命中 1 次 —— 即任何人 `git clone` 或 raw 直链即可直接取到密钥，无需任何凭据。
  - 暴露窗口：`git log -S 'zkzy-local-jwt-secret' origin/main -- .env` 仅命中 `4a41fd68`（2026-12-14，即当日新增）；历史中 `.env` 相关提交 5 个。`origin/mobile/mobile-scale-records` 的 `.env` 虽匿名 raw 可取（**`HTTP=200 bytes=637`**），但 `GOTRUE_JWT_SECRET` **0 命中**——该分支不扩大密钥暴露面，仅多一个可枚举分支，故结论与 T+0 排序不变。另 qa-auditor 实测 fork 现状：`227cc8f8` 是 `4a41fd68` 的祖先（`merge-base --is-ancestor` 成功）、fork HEAD 的 `.env` 中 `GOTRUE_JWT_SECRET` 0 命中 —— **"fork 现在干净"不等于"不会回滚取到旧对象"，也不能作为延后轮换的理由**。
- **密钥真实性已实测**（qa-auditor 独立复现，本人复核同一行）：取 `.env:5` 的 anon JWT，用 `.env:3` 的 39 字符密钥做 HMAC-SHA256 离线验签 → **签名段匹配**；anon payload `{"iss":"supabase","ref":"zkzylocal","iat":1735689600,"exp":2051222400,"role":"anon"}`，即 **2025-01-01 ~ 2035-01-01 的 10 年期自签令牌**，该串是真实签名密钥而非占位符。影响窗口至 2035 年。
- 影响分级说明：`VITE_SUPABASE_ANON_KEY` 本身属公开信息（随前端产物下发），单看它不构成泄露；**真正的问题是 JWT 签名密钥**——持有者可自签任意 claim 的令牌，包括 `{"role":"service_role"}`，PostgREST 按 role claim 走 bypassrls（Supabase 标准行为）。该提权路径为 **`[推定]`**：离线可推导，但我**未**对生产 `pg.325218.xyz` 发起验证请求（等同于未授权攻击），故不标"实测"。此外 `.env` 还公开了自建库地址 `https://pg.325218.xyz/lgdb`、项目 ref、企微 CORPID/AGENTID、入口域名白名单等完整环境指纹。
- 可利用性：**由"需仓库读权限"上修为"互联网任意人"**——公网未认证 `git clone` 即得密钥，可离线签发令牌，无需任何口令、无需接触目标系统。这是本报告唯一"零门槛、可匿名、且已完成前置暴露"的 P0。
- 修复动作（**时序以 §7.1 为准**；下列 ① 与 ② 同属 T+0 窗口，轮换不得延后）：① 从 `.env:3` 注释删除密钥，`.gitignore` 改 `*.env`/`*.env.bak*`/`.env.local` 黑名单（去掉 `!.env`、`!.env.local`），`git rm --cached .env .env.local .env.bak-20261206`；② **T+0 轮换 `GOTRUE_JWT_SECRET` 并重签 anon/publishable**（唯一真正止血；否则本地 PostgREST 立即 401 JWSInvalidSignature），会踢掉全部在线会话，需公告；③ T+0 转 private → T+1h 处理 fork/Support → T+24h `git filter-repo` 清史（必做）；④ 若同步改 CI secret 注入，**必须保留** `scripts/verify-no-cloud-refs.js` 第 4 条硬闸（产物须含 `https://pg.325218.xyz/lgdb`），否则"注入为空 → 静默打错库"；⑤ 直接删除旧云端残留 `.env.bak-20261206`。
- **GitHub 侧必须并行处理（`git filter-repo` 清不掉的部分）**：a) 仓库改为 private（`Settings → Danger Zone → Change visibility`）；b) 通知/清理 fork `xubillde/shipment-data-view`（fork 是独立副本，本仓清史不影响它；**实测 fork HEAD `227cc8f8` 是密钥引入提交 `4a41fd68` 的祖先，且 fork HEAD 的 `.env` 0 命中 —— 当前不含该密钥**；但 fork 可随时同步上游取到旧对象，仍应先设私或联系 owner 删除，且不得作为延后轮换的理由）；c) 向 GitHub Support 申请清理缓存对象/搜索索引（公网期间可能被 API/搜索/爬虫缓存）；d) 因密钥已在公网，**轮换仍是唯一有效补救**，清史只是止损与去指纹。
- 与 QA 的决策耦合：`vite.config.ts` 用 vitest `pin()` 把仓库 `.env` 钉为唯一事实源，因此"移出仓库"不能只改 `.gitignore`。

#### P0-2 `delete-user` 完全无鉴权 + service_role 删除任意用户
- 位置：`supabase/functions/delete-user/index.ts:18-27`（service_role 客户端）、`:36-37`（直接取 body）、`:71`（硬编码 `admin@example.com`）
- 证据：函数体自 `serve()` 起至删除逻辑结束**无 `auth.getUser()`、无 profiles.role 查询**。
- 可利用性：网关 `verify_jwt` 默认 true 时，任意登录账号（含 `partner`）POST `{userId}` 即删除目标账号并触发数据转移；若部署时该函数被设为 false 则完全匿名可利用。
- 修复：加 `auth.getUser()` + `profiles.role ∈ {admin, system_admin}` 判定；目标用户为 admin 时禁止删除；移除 `admin@example.com` 硬编码，改为显式 `transferToUserId` 必填 + 校验其为管理员。

#### P0-3 企业微信审批回调无签名校验，可伪造审批结果
- 位置：`supabase/functions/work-wechat-approval/index.ts:82-85`、`:210-232`；`supabase/config.toml:10`（`verify_jwt=false`）
- 证据：`handleApprovalCallback(body, supabaseAdmin)` 仅取 `sp_no`、`approve_status`，直接 `update payment_requests set status=... where work_wechat_sp_no = sp_no`，无 `msg_signature` 校验、无白名单 IP、无时间戳防重放。
- 可利用性：知道/枚举 `sp_no` 即可把 `pending_approval` 的付款单改成 `approved`，绕过财务审批。
- 修复：实现企业微信回调签名验证（`token + timestamp + nonce + encrypt` 的 sha1/AES 解密），校验 `corpId`，落库前校验状态机（仅 `pending_approval` 可迁移），加幂等键防重放。

#### P0-4 `sync-menu-permissions` 公开可写权限模板
- 位置：`supabase/functions/sync-menu-permissions/index.ts:16-24`、`:41`、`:58`
- 证据：无 `getUser()`，service_role 直接按请求体 `menuKeys/functionKeys` 覆盖 `role_permission_templates`（注释明确“获取当前 admin 角色模板”后更新）。
- 可利用性：任意调用者可重写 admin/各角色菜单与功能权限，配合其他缺陷形成提权链（如给 partner 放开财务菜单）。
- 修复：加管理员角色校验；该操作应改为构建期/运维脚本执行，不对外暴露为 Edge Function；或至少 `verify_jwt=true` + 角色白名单 + 签名。

#### P0-5 `bulk-link-logistics` 无鉴权批量污染业务数据
- 位置：`supabase/functions/bulk-link-logistics/index.ts:24`（service_role）、`:34`（`scale_records`）、`:47`（`logistics_records`）、`:67`
- 证据：`Deno.serve` 内无任何身份校验，直接按 body 批量 upsert/delete。
- 可利用性：匿名或任意账号批量篡改磅单/物流记录，直接影响运费结算与对账。
- 修复：加认证 + `is_internal_user()`/角色校验；加操作审计日志（who/what/before/after）；限制批量条数与幂等键。

### P1（7）

#### P1-1 `qiniu-upload` 无鉴权签发上传凭证
- 位置：`supabase/functions/qiniu-upload/index.ts:48` 起（读取 `QINIU_*` 环境变量生成 uploadToken），全函数无 `getUser()`。
- 影响：任意人可获取七牛上传 token 向 bucket 写入任意文件（存储滥用、恶意文件托管、覆盖发票/合同附件路径）。
- 修复：加认证 + 类型/大小/命名白名单校验；token 绑定 `scope` 前缀与过期时间；服务端二次校验上传结果归属。

#### P1-2 批量车辆处理系列无鉴权 + service_role + 第三方写
- 位置：`process-vehicles-batch/index.ts`、`process-vehicles-batch-parallel/index.ts`（`config.toml:16` `verify_jwt=false`）、`sync-vehicle/index.ts`、`batch-add-vehicle/index.ts`、`add-vehicle/index.ts:164-190`
- 影响：可被匿名批量向第三方平台创建/同步车辆（`zkzy.zkzy1688.com`），造成第三方账号风控与数据污染；`parallel` 版还放大请求量。
- 修复：统一加 `verify_jwt=true` + 内部角色校验；批量入口加限流与来源校验。

#### P1-3 车辆追踪/取 token 无鉴权，轨迹数据可被任意拉取
- 位置：`vehicle-tracking/index.ts:81` 起（无鉴权，直接用共享 token 调第三方查询）、`get-tracking-token/index.ts:13`、`sync-vehicle-tracking-ids/index.ts`
- 影响：任意调用者按 `vehicleId` 拉取任意车辆轨迹/定位，属个人与商业敏感数据泄露；`get-tracking-token` 直接外发第三方会话 token。
- 修复：加认证 + 数据权限（仅可见本伙伴/本项目车辆）；token 接口禁止对外，改内部调用。

#### P1-4 77 个 SECURITY DEFINER 函数对 authenticated 无内部权限守卫
- 证据：按文件字典序取各函数**最新定义**，筛 `SECURITY DEFINER` 且非触发器、体内无 `has_function_permission|is_admin()|is_finance_or_admin|is_internal_user()|auth.uid()` → 77 个。代表：
  - `20251029_fix_invoice_request_data_sort_by_auto_n.sql` → `public.get_invoice_request_data`
  - `20250122_update_hierarchy_to_owner_only.sql` → `public.get_hierarchy_statistics`
  - `update_payment_requests_filter_with_all_params.sql` → `public.get_payment_requests_filtered`
  - `batch_update_logistics_records`、`delete_single_logistics_record`、`get_finance_reconciliation_by_partner_1115`、`generate_auto_number`
- 边界：G2（`202612121310_security_grants_G2_revoke_anon.sql:73`）已对 public 全部函数 `REVOKE ALL FROM anon, PUBLIC`，故 **anon 不可调用**；但 `authenticated` 保留 EXECUTE → **任一伙伴账号可调用财务/物流读写函数，读改他人数据**（水平越权）。
- 修复：逐个补 `has_function_permission('<领域>.<动作>')` 或行级 owner 校验；对纯查询函数加 `WHERE partner_id = current_partner_id()`；写函数加状态机与 `FOR UPDATE`。

#### P1-5 `merge_payment_requests` 仍缺“同一付款方”校验
- 位置：`supabase/migrations/202612121206_fix_f9_merge_unmerge_payment_requests.sql`
- 现状：已补 `auth.uid()` 非空、`has_function_permission('finance.create_payment_request')`、`status='Pending'`、`FOR UPDATE`；但**未见**对合并的各 `payment_items` 的 `paying_partner_id` 一致性校验（`grep paying_partner` 仅剩注释）。
- 影响：可把不同收款方的付款项合并为一张付款单，造成付款对象错配（财务风险）。
- 修复：合并前 `SELECT DISTINCT paying_partner_id` 必须为 1，否则 `RAISE EXCEPTION`。

#### P1-6 登录前用户名枚举 + 文档默认口令
- 位置：`src/contexts/AuthContext.tsx:391`（裸 `fetch` 调 `rpc/get_login_email_by_username`，仅带 `apikey` 即 anon key）；`docs/上线执行记录-20261127.md:170`（`统一密码：Zkzy@2026`）、`:175-189`（`partner01~22@zkzy.local`）；`src/partner/InternalNotice.tsx:43`
- 说明：该 RPC 是 G3 唯一对 anon 放行的函数（设计内，登录需要），但返回 `email + is_active`，构成用户名→邮箱+账号存在性枚举；叠加文档明文默认口令，可对 22 个伙伴账号批量撞号。
- 修复：RPC 改为只返回布尔（是否可登录）或改由函数内部完成登录；默认口令强制首登修改；从文档中移除口令与账号清单。

#### P1-7 G4 补的 22 张表策略等价于“全员全表读写”
- 位置：`supabase/migrations/202612121310_security_grants_G4_policies_rls_no_policy.sql`
- 证据：对 22 张“RLS=on 但 0 策略”的表各建 `FOR ALL TO authenticated USING(true) WITH CHECK(true)`，含 `invoice_receipt_records`、`invoice_request_details`、`internal_vehicles` 等。
- 影响：RLS 形同虚设，任一登录账号可读写发票回单、请款明细等敏感表；与 P1-4 叠加进一步放大。
- 修复：按业务域改写为 `USING (partner_id = current_partner_id() OR is_internal_user())`；写策略区分角色。

### P2（6）

#### P2-1 CORS 全量 `*`
- 位置：24/27 个函数 `Access-Control-Allow-Origin: '*'`（`bulk-link-logistics`、`get-filtered-payment-requests`、`log-contract-access` 未设置，反而靠浏览器默认拒绝，行为不一致）。
- 影响：任意站点可跨域调用（配合无鉴权函数风险放大）；不构成单独利用。
- 修复：生产环境改为固定前端域名白名单，统一 `_shared/cors.ts`。

#### P2-2 无鉴权的信息类函数
- 位置：`baidu-map-key/index.ts`（外发地图 key）、`pdf-proxy/index.ts`、`pdf-proxy-simple/index.ts`（URL 代理，存在 SSRF 面）、`get-filtered-payment-requests/index.ts`
- 修复：key 改为前端直配或加域名限制；pdf-proxy 加目标域名白名单与认证。

#### P2-3 前端排序列可控
- 位置：`src/pages/ContractManagement.tsx:265-267` `query.order(sortBy, ...)`，`sortBy` 来自 `filters.sort_by`
- 影响：PostgREST 对 order 字段有白名单校验，注入面低，但会暴露表结构/报错信息。
- 修复：前端维护允许排序字段枚举。

#### P2-4 文档中存在 anon key 字面量
- 位置：`docs/Lovable环境变量配置说明.md:39`（`VITE_SUPABASE_ANON_KEY=eyJ...`）
- 说明：anon key 本属公开信息，但与 P0-1 叠加说明密钥管理无边界。
- 修复：文档改用占位符。

#### P2-5 `config.toml` 仍指向旧云端 project_id
- 位置：`supabase/config.toml:1` `project_id = "mnwzvtvyauyxwowjjsmf"`
- 影响：本地 CLI 操作可能误连云端；与 `.env.bak-20261206` 的残留配置一致，属本地化改造未收尾。
- 修复：改为本地项目标识。

#### P2-6 Storage 策略缺失（未验证）
- 现状：migrations 中检索 `storage.buckets`/`storage.objects`/`createBucket` 均无结果；代码检索 `getPublicUrl`/`createSignedUrl` 亦无结果（可能封装在别处）。
- 影响：`excel-templates`、`payment-requests`（按代码推断的 bucket 名）若为 public，则发票/证件照可被任意人直链下载。
- 修复：在 Dashboard 核查 bucket 公开性，改为 private + 签发短时 signed URL；策略纳入 migrations 管理。
- 标注：`[未验证]` — 未连接生产 Storage 做实际匿名 GET 探测。

---

## 四、27 个 Edge Function 鉴权现状表

判据：`auth.getUser()` 是否存在（认证）、是否有角色/权限判定（鉴权）、是否使用 service_role（越权后果）、CORS、风险级。

| # | 函数 | 认证 | 角色/权限校验 | service_role | CORS | 风险 |
| --- | --- | --- | --- | --- | --- | --- |
| 1 | add-vehicle | 无 | 无 | 否 | `*` | P1（匿名写第三方车辆） |
| 2 | admin-reset-password | 有 | 有（`profiles.role==='admin'`，:50-57） | 是 | `*` | 低 |
| 3 | amap-geocoding | 有 | 无（`verify_jwt=true`） | 否 | `*` | P2 |
| 4 | baidu-map-key | 无 | 无 | 否 | `*` | P2（key 外发） |
| 5 | batch-add-vehicle | 无 | 无 | 是 | `*` | P1 |
| 6 | bulk-link-logistics | 无 | 无 | 是 | 未设 | **P0-5** |
| 7 | create-user | 有 | 有（admin/system_admin，:85-97） | 是 | `*` | 低 |
| 8 | delete-user | **无** | **无** | 是 | `*` | **P0-2** |
| 9 | export-excel | 有 | 有（RPC `is_finance_or_admin`，:38） | 是 | `*` | 低 |
| 10 | get-approvers | 有 | 无（认证即可） | 是 | `*` | P2 |
| 11 | get-filtered-payment-requests | 无 | 无 | 否 | 未设 | P2 |
| 12 | get-tracking-token | 无 | 无 | 否 | `*` | P1（token 外发） |
| 13 | log-contract-access | 有 | 无（认证即可，写审计） | 否 | 未设 | 低 |
| 14 | pdf-proxy | 无 | 无 | 否 | `*` | P2（SSRF） |
| 15 | pdf-proxy-simple | 无 | 无 | 否 | `*` | P2（SSRF） |
| 16 | process-vehicles-batch | 无 | 无 | 是 | `*` | P1 |
| 17 | process-vehicles-batch-parallel | 无 | 无（`verify_jwt=false`） | 是 | `*` | P1 |
| 18 | qiniu-upload | 无 | 无 | 否（用 QINIU_*） | `*` | P1（上传凭证） |
| 19 | sync-menu-permissions | **无** | **无** | 是 | `*` | **P0-4** |
| 20 | sync-vehicle | 无 | 无 | 是 | `*` | P1 |
| 21 | sync-vehicle-tracking-ids | 无 | 无 | 是 | `*` | P1 |
| 22 | update-user | 有 | 有（admin/system_admin，:102-105） | 是 | `*` | 低 |
| 23 | update-user-password | 有 | 有（self 或 admin，:107-108） | 是 | `*` | 低 |
| 24 | username-login | 无（设计内，`verify_jwt=false`） | 口令校验 | 是 | `*` | 中（枚举面见 P1-6） |
| 25 | vehicle-tracking | 无 | 无 | 否 | `*` | P1（轨迹泄露） |
| 26 | work-wechat-auth | 无（设计内，`verify_jwt=false`） | OAuth 校验 | 是 | `*` | 中 |
| 27 | work-wechat-approval | 有（submit 路径） | 无角色校验；**callback 路径无签名** | 是 | `*` | **P0-3** |
| — | delete-user-v2 | — | — | — | — | 空目录（无 index.ts） |
| — | sync-vehicle-id | — | — | — | — | 空目录（无 index.ts） |

统计：完全无认证 **16** 个（#1,4,5,6,8,11,12,14,15,16,17,18,19,20,21,25），另 2 个（#24 username-login、#26 work-wechat-auth）为设计内登录入口；其中使用 service_role 的 **9** 个（#5,6,8,16,17,19,20,21,27）；有角色/权限校验的仅 **5** 个（#2,7,9,22,23）。

---

## 五、逐项核实结论（对应任务 5）

| 缺陷 | 当前状态 | 位置 |
| --- | --- | --- |
| `void_and_delete_invoice_requests_1126` 不校验状态 | **已修复** | `202612121202_fix_f3_f4_void_and_delete_requests.sql`：已加 `has_function_permission('finance.void_invoice')`、`FOR UPDATE`、`status NOT IN ('Pending','Approved')` 及已收款跳过 |
| 付款合并不校验同一付款方 | **未修复** | `202612121206_fix_f9_...sql`：权限/状态/行锁已补，付款方一致性仍缺（P1-5） |
| 未登录查询用裸 fetch + apikey | **代码仍在，风险已降** | `AuthContext.tsx:391` 等；G2 撤销 anon 表权限后，裸 anon 请求对敏感表会失败，仅 `get_login_email_by_username` 可通（P1-6） |

---

## 六、未验证项

1. Storage bucket `excel-templates`、`payment-requests` 的 public/private 标记与实际匿名可达性 — `[未验证]`（未对生产 Storage 发探测请求）。
2. 77 个无守卫 SECURITY DEFINER 函数在生产库上的实际 `GRANT` 是否与 G2 迁移一致 — `[未验证]`（未连库查询 `proacl`）。
3. **两条要分开结论，不要混**：
   - 「能否直接拿到 `service_role` 密钥」= **否**。三文件键数 9/5/6，`grep` 全仓无 `SUPABASE_SERVICE_ROLE_KEY`、无 corp secret；`GOTRUE_JWT_SECRET` 仅 `.env:3` 一处。
   - 「能否自签 `role=service_role` 令牌」= **是**。密钥真实性已离线验签实测，构造 `{"role":"service_role"}` payload 并签名成立（签名自洽，不依赖任何服务端配合）；该令牌**是否被生产 PostgREST 按 bypassrls 放行**仍为 `[推定]`（验证需对 `pg.325218.xyz` 发请求 = 未授权攻击，未执行）。
   - 补充（不依赖连库即成立）：即便 bypassrls 不成立，自签 `role=authenticated` + 任意真实用户 `sub` 的令牌仍可**绕开口令与登录校验**直接以该用户身份调用 Edge Functions / RPC，因为网关 `verify_jwt` 只验签名、不验"该会话是否真实存在"。这条把"密钥泄露"的风险从"可能提权"扩大为"可冒充任一在职员工"，无需爆破口令。
4. 云端 Edge Functions 部署的实际 `verify_jwt` 配置是否与本仓库 `config.toml` 一致 — `[未验证]`（云端经 Cloudflare Tunnel + nginx 兼容层 3011 转发，网关层可能另有鉴权）。

---

## 七、修复优先级建议

### 7.1 P0-1 执行顺序（team-lead 裁定，顺序即结论，不得调整）

**T+0（立即，唯一真正止血的动作）：轮换 `GOTRUE_JWT_SECRET`**，并同步重签全部现存令牌（否则全端掉线），公告维护窗口。
理由：转 private、删 fork、清史**都不能让已流出的密钥失效** —— raw 内容有 CDN 缓存、`xubillde` 的 fork 是独立仓库（上游转 private 不影响它）、已 clone 的副本更不受影响。只有轮换能把"公网那串字符串"变成废值。

**T+0 同步：仓库转 private。** 减少后续扩散，但不能替代轮换。

**T+1h：处理 fork `xubillde/shipment-data-view`。** GitHub 上 fork 不能由上游 owner 直接删除，必须 ① 联系 fork owner 删除，或 ② 提交 GitHub Support 的敏感数据清除请求（secret scanning / DMCA），让 GitHub 清理 **fork network 中的 blob 与 cached views**。只转 private 不动 fork = 密钥仍公开。

**T+24h：清史（`git filter-repo` + 全员重 clone）。** 在 public 已确认前提下必做，但排在轮换之后 —— 作用是"让未来 clone 者拿不到旧值"，不是止血。成本实测：2636 commits / 2077 跟踪文件 / `.git` 36 MB / 单 remote（QA 本机数据，未复核）。保留 `scripts/verify-no-cloud-refs.js` 第 4 条硬闸（产物须含 `https://pg.325218.xyz/lgdb`）。

其他修复并入各自缺陷条目，按原优先级推进：`delete-user`/`sync-menu-permissions`/`bulk-link-logistics` 加鉴权、`work-wechat-approval` 回调加签名（P0）；`qiniu-upload`/车辆追踪/批量系列、G4 22 张表策略、`merge_payment_requests` 付款方一致性（P1）；77 个 SECURITY DEFINER 补守卫、统一 CORS、Storage 策略入库、文档去敏（P2）。

### 7.2 环境指纹一并公开（P0-1 关联项，需单独处置；QA 报告对应 §7.5）

`pg.325218.xyz/lgdb`（自建库地址）、`VITE_WORK_WECHAT_CORPID=ww074db5e6770417d9`、`VITE_WORK_WECHAT_AGENTID=1000002`、`zkzy.325218.xyz`（入口域名）随 `.env` 一并公开：

- 前两者可用于构造针对性攻击（企微应用标识 + 目标库地址可拼出可信度较高的钓鱼/回调伪造素材，与 P0-3 无签名回调叠加）。
- 后者是钓鱼域名素材（近似域名、伪造入口页）。
- **转 private 后这些仍留在 git 历史、fork network 与 CDN/搜索缓存中** —— 与密钥不同，它们无法"失效"，只能靠 7.1 的 T+1h（fork）与 T+24h（清史）降低可得性，并靠监控（仿冒域名/异常回调）长期兜底。

---

### 决策记录：③ 历史重写的定级（2026-12-14）

- **team-lead 初裁**：③（`git filter-repo` 清史）不做，降为 P2 可选；理由为"轮换后旧密钥已成失效字符串"，代价（全员重 clone、哈希全变、分支/PR/CI 凭证失效）高于收益。并设三条升级条件：(a) 远端曾被设为 public 或分享给外部；(b) 存在 fork / 他人克隆副本；(c) 有证据表明 `.env` 内容已流出。
- **sec-auditor 核查结果：条件 (a) 与 (b) 同时命中，(c) 由 (a) 必然成立**：
  - (a) 命中：`GET https://api.github.com/repos/amai2222/shipment-data-view` 返回 `"private": false`、`"visibility": "public"`；仓库自 `2025-07-10` 创建，最近推送 `2026-12-13T22:29:55Z`。
  - (b) 命中：`forks_count: 1`、`network_count: 1`，公开 fork 为 `xubillde/shipment-data-view`（`created_at 2026-10-13T14:24:09Z`）。
  - (c) 成立：公网 + `origin/main` 树内 `.env` blob `adcd8bf2…` 与本地同 hash、内含 `GOTRUE_JWT_SECRET` → 内容处于"任何人可下载"状态，属已流出。暴露起于 `4a41fd68`（2026-12-14）。
  - 无其他 remote / 无镜像 / 无 `url.*` 改写（`.git/config` 仅 origin 一条，`git config --get-regexp '^url\.'` 为空）。
- **最终裁定（team-lead）：③ 升为必做**，条件已命中且经其独立两步验证无歧义：
  - 匿名 `curl https://raw.githubusercontent.com/amai2222/shipment-data-view/main/.env` → **HTTP 200 / 1647 B**，不带任何凭证可下载完整 `.env`（本人复核：`HTTP=200 bytes=1647 time=0.232s`）。
  - `git rev-parse origin/main:.env` = `adcd8bf22b0741dd367cfdd38b8d25ebe4469931` = 本地 `git hash-object .env`，远端 blob 与本地**逐字节一致**，第 3 行即明文签名密钥。
  - 执行顺序见 7.1（T+0 轮换 → T+0 转 private → T+1h 处理 fork → T+24h 清史），顺序即结论。
- **保留的一条常识**：密钥一旦公网可见，轮换才是唯一有效补救；清史的目的是止损与去环境指纹，不能替代轮换。

---

## 八、审核边界（只读声明）

本次对 GitHub 侧**未做任何写操作**：未转 private、未联系 Support、未处理 fork、未推送/删除分支或提交。全部动作仅为未认证只读 GET（`api.github.com` 仓库元数据、`raw.githubusercontent.com` 文件内容）与匿名 `git ls-remote --heads` / 本地 `git rev-parse`、`git hash-object`、`git log -S`。

对生产 `pg.325218.xyz/lgdb` **零请求**（含"旧 token 是否 401"这类负向断言亦未执行，须 team-lead 明确授权与公告窗口后再做）。因此报告中凡涉及"生产是否放行/是否生效"的判断均标 `[推定]`，与"签名自洽已实测"严格区分，未将推定改写为实证。
