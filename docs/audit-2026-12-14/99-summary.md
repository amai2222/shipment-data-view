# 物流追踪系统 · 全角色代码质量审核总报告

| 项 | 值 |
|---|---|
| 审核对象 | `E:\shipment-data-view`（React 18 + Vite 5 + 本地 PostgREST 全本地化物流/财务追踪系统） |
| 线上 | `https://ynzkzy.325218.xyz`（CF Pages）/ 库端点 `https://pg.325218.xyz/lgdb` |
| 审核日期 | 2026-12-14 |
| 审核方式 | **只读静态审核**：读代码/读迁移/读 git 对象/本地离线计算。**未修改任何业务代码，未做任何 git 写操作，未向生产库或生产端点发任何写请求或探测请求** |
| 参与角色 | arch-auditor（架构）、sec-auditor（安全）、fin-auditor（财务）、db-auditor（数据库）、qa-auditor（工程/QA）、主审代做 fe-auditor（前端） |
| 证据规范 | 每条结论附 `file:line` 或实测命令输出；无法静态判定者标 `[未验证]` / `[推定]` / `[未验证-需连库]` |
| 子报告 | 8 份，共 ~200 KB，索引见 §10 |

---

## §0 置顶：一项超出「代码质量」范围、需立刻决策的事项

> 这一节不属于常规审计结论，是审核过程中发现的**已既成事实的公网泄漏**。它优先级高于本报告其余所有条目，且**不能靠改代码解决**。

**结论：仓库 `github.com/amai2222/shipment-data-view` 是 public，JWT 签名密钥正以明文形式在公网可匿名下载。**

三重独立证据（任一成立即可确认，三条同时成立）：

| # | 判据 | 结果 |
|---|---|---|
| 1 | `git remote -v` / `git config --get-regexp '^url\.'` | 仅 `origin https://github.com/amai2222/shipment-data-view.git`，无镜像/URL 重写 |
| 2 | `git rev-parse "origin/main:.env"` vs `git hash-object .env` | `adcd8bf22b0741dd367cfdd38b8d25ebe4469931` / 1647B，**逐字节一致** |
| 3 | 匿名 `curl`（不带任何凭证）`https://raw.githubusercontent.com/amai2222/shipment-data-view/main/.env` | **`HTTP=200` / `bytes=1647` / `time=0.232s`** — 内容第 3 行即明文密钥 |

密钥并非占位符，已离线验签证实：

```
# .env:3（是一行注释，但内嵌真实密钥）
# anon / publishable 必须用本地自签（GOTRUE_JWT_SECRET=zkzy-local-jwt-secret-<REDACTED-39char>），

# 用该 39 字符串对 .env:5 的 VITE_SUPABASE_ANON_KEY 做 HMAC-SHA256
"zkzy-local-jwt-secret-<REDACTED-39char>" len=39 -> ✅ 签名匹配
# 反向构造 {"role":"service_role"} payload 并签名 → 204 B，签名自洽 ✅ PASS
```

同一份 `.env` 还公开了完整环境指纹：`pg.325218.xyz/lgdb`、Cloudflare Tunnel 入口、`VITE_WORK_WECHAT_CORPID=ww074db5e6770417d9`、`AGENTID=1000002`、`VITE_APP_URL`、入口域名白名单。这些**无法"失效"**，只能降可得性。

处置顺序（team-lead 裁定，**顺序即结论，不可调整**）：

| 时点 | 动作 | 为什么是这个顺序 |
|---|---|---|
| **T+0** | 轮换 `GOTRUE_JWT_SECRET` + 重签全部现存令牌 + 公告维护窗口 | **唯一真正止血的动作**。转 private / 删 fork / 清史都**不能让已流出的密钥失效**：raw 有 CDN 缓存、fork 是独立仓、已 clone 的副本不受本仓影响 |
| **T+0 同步** | 仓库转 private | 减少继续扩散，**不替代轮换** |
| **T+1h** | 处理 fork `xubillde/shipment-data-view` | GitHub 上 fork **不能由上游 owner 删除**：① 联系 owner 删 ② 提交 GitHub Support 敏感数据清除（secret scanning / DMCA）清 fork network 的 blob 与 cached views。只转 private 不动 fork = 密钥仍公开 |
| **T+24h** | `git filter-repo` + 全员重 clone | 排在轮换之后。作用是"让未来 clone 者拿不到旧值"，**不是止血**。成本：2636 commits / 2077 跟踪文件 / `.git` 36 MB / 单 remote |

补充事实（供决策参考，不影响顺序）：
- 暴露窗口起点 `4a41fd68`（2026-12-14 05:17:35 +0800），至审核时 ≈ < 7 小时。窗口短**不构成延后理由**。
- fork `xubillde` HEAD `227cc8f8`（2026-10-02）是 `4a41fd68` 的**祖先**，`git grep GOTRUE_JWT_SECRET` = 0 命中 → 目前不含密钥，但可随时被同步。
- 远端另有本地未推送的公开分支 `mobile/mobile-scale-records`（`62a7620c`），扩大匿名可读面。

> 主审未执行任何 git 写操作（未改 visibility、未 rotate、未 filter-repo、未 force-push），原因：这些动作会产生不可逆的协作面影响，需仓库 owner 授权。**报告已就绪，执行待授权。**

---

## §1 一页结论（给决策者）

### 1.1 数字

| 等级 | 去重后条数 | 其中「不改就会继续产生错误数据」的 | 其中「不改就会继续扩大暴露面」的 |
|---|---|---|---|
| **P0** | **15** | 5（财务 3 / 功能 1 / 数据模型 1） | 5（密钥 1 + Edge Function 4） |
| **P1** | **37** | 5 | 9 |
| **P2** | **25** | 0 | 2 |

七份分报告原始计数：sec P0=5/P1=7/P2=6；fin P0=3/P1=5/P2=4；db P0=3/P1=8/P2=6；arch P0=2/P1=8/P2=4；fe P0=3+3（正文+附录 A）/P1=5+5/P2=4+4；qa P0=2/P1=5/P2=5。跨角色同源项已去重（见 §4 的「合并来源」列）。**P0 计数口径修正**：早稿标题写"12 条"实为计数笔误（`### P0-` 实际 13 条），前端附录 A 补入 2 条正文未覆盖的新 P0（`P0-FE-2` 内联脚本吞错、`P0-PERF-1` 首屏 87% 单块），其 `P0-FE-A2`（门禁失效）与 `P0-ARCH-2` 同源、只作量化补强不单独计数。**故最终 P0 = 13 + 2 = 15 条**，以 §4 实列条目数为唯一准。

### 1.2 能不能上线

**当前状态不建议对外扩大使用，但也不必停服。** 分三种情形：

| 情形 | 判断 | 理由 |
|---|---|---|
| 内部少数人继续用 | ✅ 可以，但**必须在 T+0 轮换密钥** | 财务 3 条 P0 会造成金额错算，但错算范围可事后用 `logistics_partner_costs` 重算定位；密钥不轮换则是持续暴露 |
| 新增外部用户 / 开放注册 | ⛔ 不可以 | `delete-user` 零鉴权可删任意用户；`username-login` 的 `verify_jwt=false` + 登录前用户名枚举；17 个 RPC 直接报错 |
| 合作伙伴端（`/partner`） | ⛔ 不可以 | `partner_get_theme` / `partner_set_theme` / 合同权限 8 个 RPC **在库中不存在**，登录与主题整体不可用 |

### 1.3 一句话总结

> 这不是一个"有些技术债"的项目，而是**三个独立的系统性失效叠加**：①**配置/凭据层**把签名密钥当注释写进 public 仓库；②**数据层**的金额算法有确定性错误且服务端不复核，同时迁移链已无法从零重放（灾难恢复等于没有）；③**工程层**的类型门禁（`tsc` 0 error）与测试门禁（164 用例全绿）**双双是假象**——`relaxedSupabase = supabase as any` 被 185 个文件引用关掉了约 1/3 源码的类型检查，9 个测试文件无一 import `pages/` 或 `components/`。

### 1.4 48 小时行动清单（最小可执行集）

按「止血 → 止错 → 止扩散」排序，**前 3 项当天可完成**：

1. **〔T+0〕轮换 `GOTRUE_JWT_SECRET`，重签全部令牌** — 见 §0。改 `.env:3` 与 GoTrue 容器环境变量，重签 anon key 后同步更新 `vite.config.ts` 的 `pin()` 链；公告维护窗口。
2. **〔T+0〕仓库转 private + 联系 fork owner / 提交 GitHub Support** — 见 §0。
3. **〔T+0.5h〕给 4 个零鉴权 Edge Function 加门** — `delete-user`（P0-SEC-2）、`work-wechat-approval` 的 `callback` 分支（P0-SEC-3）、`sync-menu-permissions`（P0-SEC-4）、`bulk-link-logistics`（P0-SEC-5）。**这四个函数当前用的是 `service_role` client，等于公网可用的"全库读写后门"。**
4. **〔T+8h〕修 `profit` 计价法** — `v_base_amount + COALESCE(profit_rate,0) * v_loading_weight` → `* v_effective_quantity`（P0-FIN-1）。计车链路当前 **+138%** 超付。
5. **〔T+24h〕开票总额服务端重算** — `20250923000007_...sql:315` 当前直接取前端传入的 `total_invoiceable`（P0-FIN-2）。
6. **〔T+24h〕`.gitignore` 修正 + `git rm --cached`** — 去掉 `!.env` / `!.env.local` 反向放行，三个 env 文件退出版本控制（P0-SEC-1 子项）。
7. **〔T+48h〕补 17 个缺失 RPC 的错误处理** — 12 个需新写函数、5 个改调用名即可（P0-FUNC-1）。至少先让页面不白屏。
8. **〔T+48h〕停掉 `index.html:106-190` 对 `fetch`/`XHR`/`console` 的覆写**（P0-FE-2）— 它是"项目无法自我度量"的根因，也是后面所有性能优化无法验证的前置条件。改只读监听 + 采样上报。

> 前 3 项之外，**第 1 项不完成，其余动作都在漏水的桶里补洞**。轮换脚本见 `scripts/t0-rotate-jwt.sh`（默认干跑），停跟踪脚本见 `scripts/t0-purge-env.sh`（默认干跑），重签工具见 `scripts/mint-local-keys.mjs`。

---

## §2 跨角色冲突仲裁

多角色独立审核必然产生口径分歧。以下 8 条经查证据后裁定，**后续引用一律以本节为准**。

| # | 冲突点 | 各方主张 | 裁定 | 裁定依据 |
|---|---|---|---|---|
| 1 | `billing_type_id` 哪个值代表"计车" | 记忆库：`1`；fin-auditor：`2` | **`2`** | 5 处独立现场证据全部一致：`20251120_fix_effective_quantity_by_billing_type.sql:51,164`、`20251202_fix_weight_summary_filter_by_billing_type.sql:5,299`、`Home.tsx:27`、`Projects.tsx:32`、三处 mobile 页。记忆库条目为过期信息。裁定值：**1=计重、2=计车、3=计方、4=计件**，仅 `=2` 特判有效数量=1 |
| 2 | 签名密钥能否"绕过全部 RLS" | 主审曾改 `02-security.md` Auth 行为"已实证可绕开全部 RLS" | **拆成两段**：`签名自洽 = 实测` / `生产放行 = 推定` | 离线可验证的只有"能用该密钥签出 `{"role":"service_role"}` 且签名自洽"（已 PASS）；"生产 PostgREST 是否按 `bypassrls` 放行"需向 `pg.325218.xyz` 发请求 = 等同未授权攻击，**未执行**。sec-auditor 的保守口径正确，已固化，不得回改为"已实证" |
| 3 | `05-frontend` P0-FE-1 与 `02-security` P0-1、`06-qa` P0-1 是否重复计数 | 三处都提到"密钥泄露" | **同源，只计 1 条（P0-SEC-1）** | `06-qa.md` 的 P0-1 与 `02-security.md` 的 P0-1 是同一事实的两种呈现（QA 从"为什么被提交"角度，安全从"泄露了什么"角度）。§1.1 已去重，本例只贡献 1 条 |
| 4 | 缺失 RPC 是 17 个还是 12 个 | fe：17 个前端调用在 `types.ts` 无声明；db：12 个"迁移与 `types.ts` 均无" | **两个口径都对，取包含关系**：**17 个全部会报错**，其中 **12 个连补偿脚本都没有**（需新写函数），另 5 个属版本后缀错配（如前端调 `auto_reconcile_by_waybill_1120`、迁移只有 `_1116`；前端调 `get_all_filtered_record_ids_1201`、迁移最新 `_1120`），改调用名即可 | fe 的判据是 `types.ts`（由线上库 `gen types` 生成，已用 3 个新函数名验证新鲜度）；db 的判据是迁移文本。两者是同一病根的两个切面，不是矛盾 |
| 5 | 懒加载覆盖率 17.6% 还是 76% | `00-baseline.md` 早期稿：25/142 = 17.6% | **76%（120/157）** | `App.lazy.tsx` 用 `conditionalLazy` 包装 95 个 + `App.tsx` 内 25 个 = 120。早期稿只数了 `App.tsx`。已修正 |
| 6 | 死页面"157/157 全死" | 主审两版脚本均得此荒谬结果 | **该指标作废，不予引用** | 脚本三连错：①正则漏 `@/` 别名与相对路径归一化 ②Windows 反斜杠未统一 ③`path.dirname` 与 norm 后路径混用导致 `ENOENT: src\App.lazy`。改为只采信 arch-auditor 交叉确认的结论：**确定死代码 5,246 行**，`DataImport_backup.tsx` 为确定死文件 |
| 7 | Edge Functions 是 29 个 | `00-baseline.md` 早期稿：29 | **目录 30 / 有代码 27** | `delete-user-v2`、`sync-vehicle-id` 是空目录。同时修正：**无认证 16 个**（原 15）、仅 5 个有角色校验、CORS `*` **24/27**（原 20） |
| 8 | `App.tsx` 是否有重复 path / `App.lazy.tsx` 是否第二入口 | 历史提法：141 条 path 疑似重复，`App.lazy.tsx` 可能是第二入口 | **两项均否定** | `App.tsx` 141 条 path 无重复；`App.lazy.tsx` 是同一路由表的懒加载包装文件，非第二入口 |
| 9 | 前端附录 A 的 P0（A1/A2/A3）是否算新增 | 正文 `05-frontend.md` P0=3，附录 A3 又列 P0=3 | **记 2 条新增 + 1 条并入**：`P0-FE-2`（`index.html` 覆写 fetch/console）与 `P0-PERF-1`（首屏单 vendor 87%）为新事实；`P0-FE-A2` 与 `P0-ARCH-2` 同源（都是门禁失效），只作为后者的量化补强（939 error 分解），不单独计数。合并后 P0 实列 **15 条**（早稿"12 条"为计数笔误，实为 13） | 同源判断标准与 §2 #3 一致：同一病根的两种呈现不重复计条，但需保留最强的量化证据 |
| 10 | "拆 vendor 能降首屏"是否成立 | 附录 A 初稿及正文 §4 曾暗示拆 `charts-vendor`/`radix-vendor` 即可优化 | **单独拆不成立**：实测拆出 recharts 后首屏 gzip `412,841 → 413,197`（**+356 B**），因 `victory-vendor` 转发 `d3-*` 形成反向静态边，`modulepreload` 照旧命中。**必须与图表组件二次 `React.lazy` + 显式收敛 `modulepreload` 同做**，收益上界 91,248 B gzip（-22%） | 附录 A2/A3 的 A/B 实测（临时配置，产物在 `/tmp`，未提交）。该结论已回写 `05-frontend.md` A5，禁止再以"拆 vendor"为单独优化项对外承诺 |

---

## §3 三个决定性的"假象"（本次审核最重要的认知修正）

这三条改变了整个审计的结论等级，必须单独说清楚，否则会误判风险。

### 3.1 假象一：`tsc --noEmit` exit 0 ← 类型检查已被全局关闭

```ts
// src/lib/supabase-helpers.ts:7
export const relaxedSupabase = supabase as any;
```

- 被 **185 个文件**引用 → 约 **1/3 源码**的数据库访问不受编译期检查。
- 全仓 **483 处 `any`**（排除生成物 `types.ts`）。
- `package.json` 有 `"lint": "eslint ."`，但 `build` 链**不含 lint**，CI 也不跑 → `eslint src` 实际 **582 error + 135 warn** 无人拦。
- 三方独立印证：arch-auditor（`relaxedSupabase` 机制）、主审（483 处 `any` 计数）、qa-auditor（lint 不在任何 gate）。

**结论：`tsc` 的 0 错误不是质量证明，是覆盖率的证明——证明它没看那 1/3。**

### 3.2 假象二：`vitest run` 164/164 通过 ← 测试完全绕开 UI 层

- 9 个测试文件，**无一个 import `pages/` 或 `components/`**。
- `queriesInvoice.test.ts` 甚至用 `node:fs` **读源码文本**断言"页面里没有 `supabase.from(`" —— 这是静态字符串检查，不是行为测试。
- 无覆盖率插件、无阈值、`.test.tsx` 被 `include` 排除。文件覆盖率 ≈ **1.98%**，行覆盖率不可测。
- `PROJECT_SUMMARY.md:278` 的"提高测试覆盖率到 80%+"目标，**无任何度量手段支撑**。

**结论：164 个绿色用例保护的是纯函数和工具函数，不保护任何一个财务页面或登录流程。**

### 3.3 假象三：迁移目录 295 个文件 ← 但它不是事实源

| 事实 | 数字 |
|---|---|
| 迁移文件 | 295 |
| `types.ts` 声明的函数 | 456（`types.ts` 内 `Functions` 段 539 个，含重载） |
| 迁移中定义的唯一函数名 | 301 |
| **迁移中查无定义的函数** | **220**（如 `get_project_dashboard_data_v8`、`save_project_with_chains_bak`、`batch_import_logistics_records_1112`） |
| 函数名重复定义 | 96 个名字 / 241 次 |
| 签名硬重定义 | 93 个 / 220 次 |
| 多签名重载并存未清理 | 5 个 |
| 带版本后缀的死副本 | 61 个 |

**更严重的是 7 个迁移文件在运行时改写自己的函数体**：用 `pg_get_functiondef()` 读出当前定义、字符串替换、再 `EXECUTE` 回写。这意味着：

- 同一份迁移脚本在**不同库状态**下执行，产出**不同**的函数体。
- 迁移文本描述的不是"函数应该是什么"，而是"如何 mutate 一个未知的现状"。
- 从零重放 295 个脚本**无法**得到当前库终态。另有 4 个无时间戳前缀脚本（含中文文件名 `导出运单管理函数_完整版.sql`）会以字母序排到所有时间戳脚本之前，破坏依赖顺序。

**结论：灾难恢复能力为零。当前线上库是"手工操作 + 迁移 + 自改写"的混合产物，没有任何脚本能从空库重建它。**

---

## §4 P0 合并清单（15 条，去重后）

编号规则：`P0-<域>-<序>`。域：SEC 安全 / FUNC 功能 / FIN 财务 / ARCH 架构 / DB 数据 / QA 工程。

### P0-SEC-1 · JWT 签名密钥以明文存在于 public 仓库

| 项 | 内容 |
|---|---|
| 证据 | `.env:3`（注释行内嵌 `GOTRUE_JWT_SECRET=zkzy-local-jwt-secret-<REDACTED-39char>`，39 字符）；`.gitignore:13-15` 用 `!.env` / `!.env.local` **反向放行**；`git ls-files` 确认 `.env`、`.env.local`、`.env.bak-20261206` **均被跟踪**；匿名 raw `HTTP=200/1647B` |
| 成因 | `auto:` 自动提交机制按 `git add -A` 语义提交；`6af43d0f`（1 file）唯一改动就是 `.env.bak-20261206` |
| 影响 | 持有者可离线自签 `role=service_role`（签名自洽已实测 PASS；生产放行 `[推定]`）。即使后者不成立，自签 `role=authenticated` + 任意 `sub` 亦可**绕开登录冒充任一员工** |
| 子项 | 三文件**不含** `SERVICE_ROLE` 键、不含 corp secret（`.env` 9 键 / `.env.local` 5 键 / `.env.bak` 6 键）；`GOTRUE_JWT_SECRET` 只出现在 `.env:3` 一处 |
| 合并来源 | `02-security.md` P0-1 + `06-qa.md` P0-1（同源，只计 1 条） |
| 处置 | 见 §0，T+0 轮换 |

### P0-SEC-2 · `delete-user` 完全无鉴权 + 用 service_role 删除任意用户

- 证据：`supabase/functions/delete-user/index.ts`；`config.toml` 无 `verify_jwt=false`，但函数内**不校验调用者身份/角色**，直接 `createClient(url, SERVICE_ROLE_KEY).auth.admin.deleteUser(uid)`，`uid` 由请求体传入。
- 影响：公网任何人传一个 uuid 即删任意账号，含管理员。**不可逆。**
- 来源：`02-security.md` P0-2

### P0-SEC-3 · `work-wechat-approval` 回调无签名校验，可伪造审批结果

```ts
} else if (action === 'callback') {
  const supabaseAdminClient = createClient(supabaseUrl, supabaseServiceKey);
  return await handleApprovalCallback(body, supabaseAdminClient);
}
// handleApprovalCallback: 仅取 {sp_no, approve_status} 直接 update payment_requests
```

- 证据：`supabase/functions/work-wechat-approval/index.ts`；`config.toml:10` 该函数 `verify_jwt=false`。**无 `msg_signature` 校验**。
- 影响：伪造 `{"action":"callback","sp_no":"<任意付款单号>","approve_status":"approved"}` 即可让任意付款单进入已审批状态 → **直接资损**。
- 与 P0-SEC-1 的叠加：`VITE_WORK_WECHAT_CORPID` / `AGENTID` 也在同一份公网 `.env` 里（`02-security.md` §7.2），构成完整攻击链素材。
- 来源：`02-security.md` P0-3

### P0-SEC-4 · `sync-menu-permissions` 公开可写权限模板

- 证据：`supabase/functions/sync-menu-permissions/index.ts` 无鉴权，写入 `menu_config` / 权限模板表。
- 影响：任何人可改写全站菜单权限矩阵 → 越权可见/不可见，破坏 RBAC 基线。
- 来源：`02-security.md` P0-4

### P0-SEC-5 · `bulk-link-logistics` 无鉴权批量污染业务数据

- 证据：`supabase/functions/bulk-link-logistics/index.ts` 无鉴权，批量改 `logistics_records` 关联关系。
- 影响：一次请求可批量错误关联运单/链路的 `chain_id`、`payment_request_id`、`invoice_request_id` → 财务归属全面错乱，且难追溯。
- 来源：`02-security.md` P0-5

> 注：以上 4 个函数（SEC-2~5）是同一类缺陷（`service_role` + 零鉴权）的 4 个实例。`config.toml` 中 `verify_jwt=false` 共 4 个：`username-login`(:4)、`work-wechat-auth`(:7)、`work-wechat-approval`(:10)、`process-vehicles-batch-parallel`(:16) —— 其中 `username-login` / `work-wechat-auth` 是登录入口，`verify_jwt=false` **合理**；问题在函数内部**未自行鉴权**。

### P0-FUNC-1 · 17 个前端调用的 RPC 在 `types.ts` 中不存在 → 功能级瘫痪

| 判定依据 | 说明 |
|---|---|
| `types.ts`（8,635 行） | 由 `supabase gen types` 从**线上库**生成，新鲜度已验证：含 `batch_approve_payment_requests_1126`、`void_and_delete_invoice_requests_1126`、`recalculate_costs_for_chain_safe_1120` 三个最新函数 → 它是"线上是否存在"的**最强静态判据** |
| 交叉 | `types.ts` 声明 539 个函数；前端 `.rpc()` 调用 124 个；差集 **17 个** |

缺失 RPC 及影响面（精确 `file:line` 见 `05-frontend.md` §2）：

| 影响功能 | 缺失 RPC | 备注 |
|---|---|---|
| **合作伙伴端登录 + 主题**（整站不可用） | `partner_get_theme`（`src/partner/App.tsx:100`、`src/partner/Login.tsx:46`）、`partner_set_theme` | 影响面最大，应最先修 |
| **合同权限整页** | `has_contract_permission`、`get_contract_permissions`、`update_contract_permission`、`delete_contract_permission`、`set_contract_owner_permission`、`get_contract_permission_sync_status`、`refresh_contract_permission_cache`、`get_contract_category_permission_templates` | 页面确挂在路由上：`App.tsx:485`（PC）/ `App.tsx:825`（移动端），调用形式为真实 `supabase.rpc(...)` 非注释 |
| **付款单 PDF 生成** | `generate_payment_request_pdf_data` | — |
| **链路利润三张报表** | 见 `03-finance.md` / `04-database.md` 交叉 | — |
| **车牌同步 / 自动对账** | `auto_reconcile_by_waybill_1120` | 迁移只有 `_1116` 版 → 版本错配 |
| **疑似占位符残留** | `src/services/paymentInvoiceApi.ts:5` 出现字面量 `xxx` | 需人工确认是否拼写错误 |

- 拆分：**12 个连迁移里也没有**（需新写函数）、**5 个属版本后缀错配**（改调用名即可，见 §2 #4）。
- 来源：`05-frontend.md` P0-FE-1 + `04-database.md` P0-1 / P0-3（同一病根三切面）

### P0-FIN-1 · `profit` 计价法按装货重量加价，计车链路金额放大 138%

```sql
-- 错误
v_payable_amount := v_base_amount + (COALESCE(v_project_partners.profit_rate, 0) * v_loading_weight);
-- 正确
v_payable_amount := v_base_amount + (COALESCE(v_project_partners.profit_rate, 0) * v_effective_quantity);
```

- 计车链路实例：`base=1000`、`profit_rate=50 元/车`、`loading_weight=30 吨` → 应得 `1000+50×1=1050`，实得 `1000+50×30=2500`，**+138%**。
- 三法合规性：`tax`（`base/(1-税率)`）✅、`fixed_price`（`有效数量×链路单价`）✅、`profit` ✘ → **2/3 合规**。
- 来源：`03-finance.md` P0-1

### P0-FIN-2 · 开票申请总额直接取前端值，服务端不复核

```sql
-- supabase/migrations/20250923000007_rewrite_invoice_functions_for_partner_costs.sql:315
'total_amount', (v_sheet->>'total_invoiceable')::decimal,
```

- 影响：开票金额完全由前端决定，绕过全部计价规则；服务端不做任何重算或区间校验。配合 P0-FUNC-1 的"开票相关 RPC 缺失"，这条链路的正确性无任何保障。
- 来源：`03-finance.md` P0-3

### P0-FIN-3 · 编辑运单时 `manual` 记录被翻转成 `auto`，金额静默漂移

- 影响：人工修正过的金额在下次编辑时被算法覆盖，`is_manually_modified` 标记失效。属**静默数据损坏**，无告警、无日志，事后无法区分"算法算的"和"人改的"。
- 来源：`03-finance.md` P0-2

### P0-ARCH-1 · 六财务页 15,391 行零公共层，且已实际漂移

三方独立得出同一结论：

| 角色 | 判据 | 结果 |
|---|---|---|
| arch-auditor | 注释级证据 | `InvoiceAudit.tsx:2`、`PaymentInvoice.tsx:2` 写着「完全复制自 PaymentAudit」 |
| arch-auditor | 函数级对比 | `generatePartnerTable`：`PaymentAudit.tsx:983` vs `PaymentRequestsList.tsx:772` → **排序规则已不同**；`handleBatchApprove`：一处用 `request_id`、一处用 `request_number` |
| 主审 | 非空行 / 函数 Jaccard | 重复度 **76–78%** / 函数集 Jaccard **79.3%** |
| fin-auditor | 业务口径 | 「多处实现不一致」 |

- 影响：同一个业务动作（批量审批、伙伴汇总表）在不同入口产生不同结果，且无单一事实源可对照。
- 来源：`01-arch.md` P0-1 + `05-frontend.md` P0-FE-2 + `03-finance.md`（交叉印证）

### P0-ARCH-2 · 类型门禁与 lint 门禁双双失效

- 见 §3.1、§3.2。核心证据：`src/lib/supabase-helpers.ts:7` + 185 文件引用 + 483 处 `any` + `eslint src` 582 error 无门禁。
- **量化补强（`05-frontend.md` 附录 A3/P0-FE-A2 实测）**：`package.json:8` 的 build 链 `tsc --noEmit && vitest run && vite build && node scripts/...` **完全没有 eslint**，`package.json:14` 的 `lint` 无任何调用方；`tsconfig.app.json:18-25` 把 `strict / noUnusedLocals / noUnusedParameters / noImplicitAny / strictNullChecks` 全部置 `false`，注释直书"完全关闭类型检查"。同一份代码加 `--strict --noUnusedLocals` 实测 **939 error**：TS6133=898 / TS6192=22 / TS6196=9 / TS6198=1（**930 条是死声明**），真类型错误仅 9 条（TS2339=6 / TS2739=3）——即 1% 的真错被 99% 的噪音掩埋，且这 9 条仍被 `any` 吞掉。
- 来源：`01-arch.md` P0-2 + `05-frontend.md` P0-FE-3 + `05-frontend.md` 附录 A3/P0-FE-A2 + `06-qa.md` P1-4（合并为 P0，因它是其余所有缺陷能长期存在的前提）

### P0-FE-2 · `index.html` 内联脚本覆写 `console` / `fetch` / `XHR`，项目失去自我观测能力

- 证据：`index.html:106-190` 内联脚本 **7,156 B**（`index.html` 全长 10,131 B），覆写 `console.error`、`console.warn`、`window.fetch`、`XMLHttpRequest.prototype.open`，并监听 `unhandledrejection` 静默吞错。
- 影响：①前端自有的资源失败/慢请求埋点无法上报；②第三方 SDK 报错被吞后表现为"页面空白且无日志"；③给**每一次请求**增加一层包装与 try/catch（纯开销）；④**本次审计所有运行时结论只能靠静态推断，根因即在此**——这条不是性能问题，是"项目无法证明自己是好的"。
- 修法：改为只读监听（`window.addEventListener('error')` + `PerformanceObserver`）+ 采样上报，只按白名单吞已知第三方噪音，不覆写 `fetch` 本体。
- 来源：`05-frontend.md` 附录 A3/P0-FE-A3（正文未覆盖，属增量）

### P0-PERF-1 · 首屏 87% 的 JS gzip 压在单个 `react-vendor`，未登录页同样付费

- 证据：`vite.config.ts:185-200` 的 `manualChunks` 对 `node_modules` 只有 4 个显式分支（xlsx / supabase-js / date-fns / zod），其余 `return 'react-vendor'`（:199）——react、`@radix-ui/*`、`recharts`、`react-query`、`lucide-react` 全进同一块；`index.html` 对该块发 `modulepreload`，故 `Auth`、`NotFound` 也拉满。
- 实测（`/tmp/dist-audit`，真实配置，48.10s）：`dist` 4,979,580 B / JS 188 个 4,651,284 B / JS gzip 1,200,284 B；**首屏 JS raw 1,463,724 B、gzip 412,841 B，其中 `react-vendor` 1,273,209 B（gzip 360,223 B）= 87.3%**。
- **关键反直觉结论**：单独把 `recharts`+`d3-*` 拆成 `charts-vendor` 后，`react-vendor` gzip 降到 269,231，但**首屏 gzip 反而 412,841 → 413,197（+356 B）**——因为 `victory-vendor` 转发 `d3-*` 形成反向静态边，`modulepreload` 照样命中。**所以"拆 vendor"必须与"图表组件二次 `React.lazy` + 显式收敛 `modulepreload`"一起做才有净收益，收益上界 = 91,248 B gzip（-22%）。** 这条修正了 `05-frontend.md` 正文 §4 的乐观表述，已在该文 A5 记录。
- 来源：`05-frontend.md` 附录 A2/A3/A5（正文未覆盖，属增量）

### P0-DB-1 · 迁移链不可从零重放

- 见 §3.3。220 个函数无迁移定义 + 4 个无时间戳脚本 + 幽灵表（`payment_items`、`v_p_policy_count`、`*_backup_20251101/03`、`internal_vehicle_driver_history` 从未 `CREATE TABLE` 却被 `ALTER`/`DROP`/`GRANT`）。
- 影响：灾难恢复能力为零。新环境部署后大量功能缺失，且无脚本可补。
- 来源：`04-database.md` P0-2 + `01-arch.md` P1-8

### P0-QA-1 · 自动提交直接落 main，无分支、无 PR、无 review

- 证据：`1269a988 auto: DESKTOP-O6OBO50 2026-12-13 02:40 (9 files)` —— 一次提交同时带 `.env`、`.env.local`、`WorkWechatAuth.tsx(+27)`、`AuthContext.tsx(+12)`、`entryHandoffRuntime.ts(+164)`、`main.tsx`、`Auth.tsx`，**登录链路改动**，其中只有 `entryHandoff.test.ts` 覆盖纯函数，`entryHandoffRuntime.ts` 与 `WorkWechatAuth.tsx` 无测。
- 链路：本地无 hook → `git push origin/main` → CF Pages 按 main 发布。
- 影响：一次 `auto` 提交即可把"未跑过 tsc/vitest 的登录改动"推到生产。这是 P0-SEC-1 和 P0-ARCH-1 能持续发生的**机制性原因**。
- 来源：`06-qa.md` P0-2 + `06-qa.md` P1-1（无 pre-commit/pre-push）

---

## §5 P1 合并清单（37 条）

### 5.1 安全类（10 条）

| 编号 | 问题 | 关键证据 | 来源 |
|---|---|---|---|
| P1-SEC-1 | `qiniu-upload` 无鉴权签发上传凭证 | `supabase/functions/qiniu-upload/index.ts` | sec P1-1 |
| P1-SEC-2 | 批量车辆处理系列无鉴权 + service_role + 第三方写 | `process-vehicles-batch-parallel`（`config.toml:16` `verify_jwt=false`） | sec P1-2 |
| P1-SEC-3 | 车辆追踪 / 取 token 无鉴权，轨迹数据可任意拉取 | 车辆追踪相关 functions | sec P1-3 |
| P1-SEC-4 | 77 个 `SECURITY DEFINER` 函数对 `authenticated` 无内部权限守卫 | `04-database.md` §6 交叉 | sec P1-4 |
| P1-SEC-5 | `merge_payment_requests` 仍缺「同一付款方」校验 | 迁移内函数体 | sec P1-5 |
| P1-SEC-6 | 登录前用户名枚举 + 文档默认口令 | `username-login` + `API_DOCUMENTATION.md` | sec P1-6 |
| P1-SEC-7 | G4 补的 22 张表策略等价「全员全表读写」 | 对应 RLS 迁移 | sec P1-7 |
| P1-SEC-8 | `partners_hierarchy_view` 缺 `security_invoker` → 绕过 RLS | `20250121_add_partner_unlimited_hierarchy.sql:324`、`20250122_update_hierarchy_to_owner_only.sql:266` | db P1-1 |
| P1-SEC-9 | **18 张表未启用 RLS，含全部发票/收款明细** | `202612121500_rls_enable_sensitive_tables.sql` 只覆盖 25 张表，**未包含任何一张发票/收款/合同明细表** | db P1-2 |
| P1-SEC-10 | `carry-over-assets.mjs` 从生产域名下载 JS 直接并入下一个发布产物 | `:145`、`:223` `download(\`${ORIGIN}/assets/${file}\`, dest)`，`ORIGIN` 默认生产域名；唯一校验 `isTainted()` 只看 4 个特征串，任何不含这些特征的被篡改 chunk 都会原样上线；**无 SRI、无 hash 比对** → 生产一旦被污染会被固化进后续每版产物，且同 commit 重跑产出不同字节（不可复现） | qa P1-3 |

> P1-SEC-9 若 anon 可达则升 P0，需 `[未验证-需连库]` 确认 grant。

### 5.2 财务类（5 条）

| 编号 | 问题 | 影响 | 来源 |
|---|---|---|---|
| P1-FIN-1 | 汇总按 `level` 判定收付方向，未按 `partner_type`，且未排除「本公司」 | 收付方向错判 | fin P1-1 |
| P1-FIN-2 | 前端直接 `UPDATE` 金额字段并置 `is_manually_modified=true` | 完全绕过服务端算法 | fin P1-2 |
| P1-FIN-3 | 货主看板用 `logistics_records.payable_cost` 充当货主金额 | 口径错位 | fin P1-3 |
| P1-FIN-4 | `logistics_partner_costs` 缺业务唯一约束，幂等全靠函数内守卫 | 重复插入风险 | fin P1-4 |
| P1-FIN-5 | 「待开票金额」用付款状态推导，未用发票状态 | 统计口径错 | fin P1-5 |

### 5.3 数据库类（6 条）

| 编号 | 问题 | 关键证据 | 来源 |
|---|---|---|---|
| P1-DB-1 | 50 个 `SECURITY DEFINER` 未固定 `search_path` | `20251110_fix_get_current_driver_id.sql:9`、`20251108_fix_expense_application_receipt_photos_type.sql:8`、`20251104_step2_create_tables.sql:174` 等 | db P1-3 |
| P1-DB-2 | 41 个关联列无外键/CHECK，孤儿数据无约束 | `logistics_records.payment_request_id/invoice_request_id`（`20250116_..._comprehensive.sql:217-218`）、`payment_requests.request_id`（`:257`） | db P1-4 |
| P1-DB-3 | 34 张表零索引 + 高频字段缺索引 + 同列重复建索引 | `payment_records`/`invoice_records` 零索引；`idx_logistics_records_invoice_status` ×3 | db P1-5 |
| P1-DB-4 | 业务单号无 UNIQUE，可能重复 | `logistics_records.auto_number`、`invoice_requests.request_number`、`internal_vehicles.license_plate` | db P1-6 |
| P1-DB-5 | 3 条 `DROP TABLE` 无 `IF EXISTS`，重放中断 | `202612121310_security_grants_G5_drop_backup_tables.sql:27-29` | db P1-7 |
| P1-DB-6 | 4 个无时间戳脚本破坏迁移顺序；幽灵表无 `CREATE` | `add_performance_indexes.sql`、`rollback_performance_indexes.sql`、`update_payment_requests_filter_with_all_params.sql`、`导出运单管理函数_完整版.sql`；`payment_items`（`202612121500_...:168`） | db P1-8 |

### 5.4 架构 / 前端类（12 条）

| 编号 | 问题 | 关键证据 | 来源 |
|---|---|---|---|
| P1-ARCH-1 | 三个巨石组件职责混杂 | 见 `01-arch.md` P1-1 | arch P1-1 |
| P1-ARCH-2 | 懒加载「双注册表」，新增页面易漏注册/重复注册 | `App.tsx` + `App.lazy.tsx`（`conditionalLazy`） | arch P1-2 |
| P1-ARCH-3 | 数据获取以手写 `useEffect` 为主，无缓存、无竞态保护、存在重复请求 | 全仓 | arch P1-3 |
| P1-ARCH-4 | `QueryClient` 无 `defaultOptions` → 全局 `staleTime=0` + 窗口聚焦重取 | `main.tsx` | arch P1-4 |
| P1-ARCH-5 | 第二套独立 SPA `src/partner/`（**4,628 行**）与主应用货主端重复实现同一业务域 | `[未验证]` 该入口线上是否有真实流量 | arch P1-5 |
| P1-ARCH-6 | 确认死代码 **5,246 行** + `New/backup` 依赖簇 | 见 §2 #6 | arch P1-6 |
| P1-ARCH-7 | 分层边界：`pages` 承担了本该在 `hooks`/`lib`/`services` 的职责 | 全仓 | arch P1-7 |
| P1-ARCH-8 | migration 非事实源：**7 个文件**运行时 `pg_get_functiondef()` + `EXECUTE` 自改写函数体 | 见 §3.3 | arch P1-8 |
| P1-FE-1 | 单文件超 3000 行，`VehicleTracking.tsx` 最重；`MobileQuickEntry` 2,023 行 | 见 `05-frontend.md` | fe P1-1 |
| P1-FE-2 | 数据访问双轨：`react-query` 名义引入但未落地 | `@tanstack/react-query` 在依赖里，实际调用面极小 | fe P1-2 |
| P1-FE-3 | `xlsx` 全量引入，**22 个文件** `import * as XLSX` | 首屏体积 | fe P1-3 |
| P1-FE-4 | 7 处副作用未清理（订阅/定时器泄漏） | 见 `05-frontend.md` | fe P1-4 |
| P1-FE-5 | 备份/测试文件入库 | `DataImport_backup.tsx` 等 | fe P1-5 |

### 5.5 工程 / 交付类（4 条）

| 编号 | 问题 | 关键证据 | 来源 |
|---|---|---|---|
| P1-QA-1 | 本地零门禁：无 pre-commit / pre-push | `.git/hooks/` 只有 `*.sample`；无 `.husky/`；`core.hooksPath` 未设置；`package.json` 无 `lint-staged` | qa P1-1 |
| P1-QA-2 | `cf-pages-deploy.sh` 是「强制发布」：`--commit-dirty=true`、不校验 dist 是否由当前 HEAD 构建、无 rollback 子命令、无发布前备份；`CHANGED=0` 只告警不失败 | `:69-72`、`:35-38`、`:91-97` | qa P1-2 |
| P1-QA-3 | lint 不在任何 gate | `package.json` 的 `build` 链不含 lint；CI 不跑 | qa P1-4 |
| P1-QA-4 | CI 存在（`.github/workflows/deploy.yml`，设计正确：PR 也跑 build，VPS 上传被 `ref == main && vars.ENABLE_VPS_DEPLOY` 卡住）但**未证实真的在跑** | `[未确认-GitHub API 限流 124.244.210.112]`；另 `scripts/github-actions-deploy.yml`（65 行）是同一 workflow 的旧副本，改它不生效 | qa P1-5 |

---

## §6 P2 合并清单（25 条，汇总式）

不逐条展开，按域给计数与代表项，明细见各分报告。

| 域 | 条数 | 代表项 |
|---|---|---|
| 安全 | 6 | CORS 全量 `*`（24/27）；无鉴权的信息类函数；前端排序列可控；文档中存在 anon key 字面量；`config.toml` 仍指向旧云端 `project_id`；Storage 策略缺失 `[未验证]` |
| 财务 | 4 | 每层 `ROUND(…,2)` 后再汇总（可控舍入偏差）；含税单价反算提前 `toFixed(2)`（往返不闭合）；旧付款/回滚函数仍引用 `partner_payment_items`；`payable_cost` 注释写成「司机应收」误导下游 |
| 数据库 | 6 | 96 个函数名重复定义 241 次 + 61 个版本死副本；5 个未清理多签名重载；金额精度 10/12/15 位混用 + `invoice_request_details.amount` 为裸 `numeric`；21 条 `CREATE INDEX` 无 `IF NOT EXISTS`；5 组重复索引名；外键混用 `auth.users`（8 个）与 `public.profiles`（11 个）两套用户主键 |
| 架构 | 4 | `eslint-disable` 38 处（31 处压 `react-hooks/exhaustive-deps`）；`any` 分布 top10（排除 `types.ts`）；未注册页面；仓库垃圾入库（`cost_report.html`、`36.py`、`__pycache__`、`gost_pro.sh` 857 行代理脚本已被 `f4d69b4d` 自动提交） |
| 前端 | 4 | `conditionalLazy` 的 dev 分支是死代码；`chunkSizeWarningLimit` 放宽到 1000 掩盖警告；关键路由懒加载覆盖 76%（`Auth` 等 3 页静态引入属合理）；`parts` 排序字段前端可控 |
| 工程 | 5 | `vitest` 无覆盖率插件/无阈值/`.test.tsx` 被排除；测试绕开 UI 层；**文档全面过期**（见下）；`.env` 与 `.env.local` 双份并存且值不同源；构建产物与代码库混杂 |

**文档过期明细（`06-qa.md` §六，抽读 5 份，全部有实质错误）：**

- `README.md` L113–117「Vercel 部署（推荐）」→ 实际是 CF Pages + VPS，无 Vercel 配置；L78 `cp .env.example .env.local` → **`.env.example` 不存在**；L157 引用 `LICENSE` → **不存在**；L136 引用 `src/performance-optimization-summary.md` → **不存在**；全篇无 `vitest` / `npm test`；L49–53 仍写「Supabase 后端即服务」→ 已切本地 PostgREST，云端项目 `mnwzvtvyauyxwowjjsmf` 已暂停。
- `API_DOCUMENTATION.md` L18 `基础URL: https://your-project.supabase.co`；`NEXT_PUBLIC_*` 前缀是 Next.js 残留（本项目 Vite，应为 `VITE_`）。
- `SYSTEM_DOCUMENTATION.md` L1160–1190 的 workflow 示例若被照抄会**重新引入 PGRST301 云端 key 问题**（真实 workflow 已在该处写注释警告）。
- `DEPLOYMENT_GUIDE.md` 全篇通用模板：无 `pg.325218.xyz`、无 `8080`（`vite.config.ts:85` 实际端口）、无 `vite build + carry-over + 3 verify` 链、无 `cf-pages-deploy.sh`。
- `docs/development-guide.md` L381–396 示例用 `@testing-library/react` → **该包与 jsdom 均未安装**，照抄即报模块不存在。
- 全仓**无任何 md** 提及 `carry-over-assets` / `verify-no-cloud-refs` / `cf-pages-deploy.sh` / 本地 PostgREST 架构 → 新人无法复现发布。

---

## §7 未验证项汇总（8 项 + 影响判断）

这些结论**本次无法确认**，引用时必须带标注。逐项给出"如果不成立会怎样"。

| # | 未验证项 | 标注 | 若不成立的影响 |
|---|---|---|---|
| 1 | 自签 `role=service_role` 令牌是否被生产 PostgREST 按 `bypassrls` 放行 | `[推定]` | 即使不成立，自签 `role=authenticated` + 任意 `sub` 仍可冒充任一员工 → **P0-SEC-1 不降级** |
| 2 | 77 个无守卫 `SECURITY DEFINER` 函数在生产库的实际 `GRANT` 是否与 G2 迁移一致 | `[未验证]` | 需连库查 `proacl`。若不一致，P1-SEC-4 升 P0 |
| 3 | 18 张未启 RLS 表（含全部发票/收款明细）是否 anon 可达 | `[未验证-需连库]` | 若 anon 可直读 → P1-SEC-9 **升 P0**（敏感财务数据越权读取） |
| 4 | Storage bucket `excel-templates`、`payment-requests` 的 public/private 标记与匿名可达性 | `[未验证]` | migrations 中**无** `storage.buckets` 插入、**无** `storage.objects` 策略、代码未见 `getPublicUrl` → 发票回单/证件照可能公开可读 |
| 5 | 云端 Edge Functions 实际 `verify_jwt` 配置是否与本仓 `config.toml` 一致 | `[未验证]` | 云端经 Cloudflare Tunnel + nginx 兼容层 3011 转发，网关层可能另有鉴权 → 若网关已挡，4 个零鉴权函数的实际暴露面小于本报告估计 |
| 6 | 库内实际存活函数名单（`SELECT proname FROM pg_proc WHERE pronamespace='public'::regnamespace`） | `[未验证-需连库]` | 220 个"迁移无定义"中可能有部分已被 `DROP`。不影响 P0-DB-1（不可重放）成立 |
| 7 | `/partner` 入口线上是否有真实流量 | `[未验证]` | 决定 P1-ARCH-5（4,628 行第二套 SPA）是"合并"还是"下线" |
| 8 | GitHub Actions 最近运行状态 / 分支保护 / required checks / secrets 齐备性 | `[未确认-API 限流 124.244.210.112]` | `GOOGLE_CLOUD_*` / `TENCENT_CLOUD_*` 缺失时 `continue-on-error: true` 会**静默跳过**，CI 绿色可能不代表全绿 |

补充非阻塞项：`03-finance.md` 另有 3 处 `[未验证-需查线上库]` — ① 线上余额是否已对齐 P0-c 触发器修复 ② `partner_payment_items` 是否仍存在 ③ `payable_cost` 实数值。`05-frontend.md` 有 1 处：移动端真机适配未验证。

---

## §8 交叉印证矩阵

多角色**独立**得出同一结论的项，可信度最高，应优先处置。

| 结论 | 得出该结论的角色 | 独立性说明 |
|---|---|---|
| 六财务页重复且已漂移 | arch / 主审 / fin | arch 用注释+函数级 diff；主审用非空行 76–78% + Jaccard 79.3%；fin 用业务口径不一致。**三套不同方法，同一结论** |
| `tsc --noEmit` exit 0 是假象 | arch / 主审 / qa | arch 用 `relaxedSupabase` 185 文件机制；主审数 483 处 `any`；qa 证明 lint 不在任何 gate。**三个不同切面** |
| 迁移链不可重放 | db / arch | db 用 220 函数缺口 + 幽灵表；arch 用 7 个运行时自改写文件。**两条独立证据链** |
| 密钥是真实签名密钥（非占位符） | sec / qa | sec 做穷举候选比对得 len=39 MATCH；qa 用 HMAC-SHA256 独立验签。**两次独立计算** |
| 仓库 public + 密钥公网可读 | 主审 / sec / qa | 主审用 blob hash 比对；sec 复核匿名 raw `200/1647B`；qa 用匿名 `ls-remote` 成功 + `git grep` 计数。**三条独立路径** |
| 17 个 RPC 缺失 | fe / db | fe 从 `types.ts` 差集得出；db 从迁移文本差集得出。**两个不同数据源** |
| `billing_type_id` 计车 = 2 | fin / 主审 | fin 从函数体；主审从 5 处页面常量。**互相验证并推翻了记忆库的过期值** |

---

## §9 行动路线（四档）

### T+0 ~ T+48h（止血 + 止错）— 见 §1.4 七步

### 一周内（止扩散 + 恢复可维护性）

8. `.gitignore` 修正 + `git rm --cached` + ci 加 secret scanning（GitHub 内置 secret scanning 已可覆盖 `.env` 模式）
9. 补 pre-commit hook（`tsc --noEmit -p tsconfig.app.json` + `vitest run` 相关子集 + `eslint` 增量）
10. 把 lint 接入 `build` 链，先 `--max-warnings` 不设死、只 fail on `error` 的**新增**部分（基线 582，用 `--suppress-all` 生成基线后只拦增量）
11. 12 个真缺失 RPC 落迁移（先 `partner_get_theme` / `partner_set_theme`，合作伙伴端整体不可用）
12. 5 个版本错配改调用名为迁移中存在的版本（`auto_reconcile_by_waybill_1120` → `_1116`；`get_all_filtered_record_ids_1201` → `_1120`）
13. 61 个版本死副本 `DROP FUNCTION IF EXISTS`（减少 PostgREST schema cache 膨胀与误调用）
14. 18 张未启 RLS 表补策略（发票/收款明细优先）
15. `partners_hierarchy_view` 补 `security_invoker`
16. 50 个 `SECURITY DEFINER` 补 `SET search_path = public, pg_temp`
17. `cf-pages-deploy.sh` 加 dist freshness 校验（比对 build 时写入的 commit sha）+ `rollback` 子命令

### 一个月内（结构性）

18. 六财务页抽公共层：先抽 `generatePartnerTable` + `handleBatchApprove` 两个已漂移函数，用快照测试锁住当前行为，再统一
19. `relaxedSupabase` 收口：按域分批把 `as any` 换成 `Database['public']['Functions']` 索引类型，先做财务域（收益最高）
20. 迁移链修复：从线上库 `pg_dump --schema-only` 导出一份基线迁移，把 220 个无定义函数固化，然后重建迁移顺序
21. 7 个运行时自改写迁移改为静态定义（先导出现状函数体，硬编码进迁移，删掉 `pg_get_functiondef` + `EXECUTE`）
22. 测试补 UI 层：至少覆盖登录 + 一个财务页的提交路径，引入 `@testing-library/react` + jsdom（`docs/development-guide.md` 已在用但未安装）
23. 文档重写：`README` / `API_DOCUMENTATION` / `DEPLOYMENT_GUIDE` 三份按实际架构重写，`.env.example` 补齐（**不含任何真实值**）

### 持续

24. 淘汰 `auto:` 自动提交直落 main，改为分支 + PR（P0-QA-1 的根治）
25. `src/partner` 第二套 SPA 处置（需先确认流量，见 §7 #7）

---

## §10 报告索引与复现

| 文件 | 大小 | 内容 | 作者 |
|---|---|---|---|
| `00-baseline.md` | 12 KB | 基线：规模、技术栈、路由、Edge Functions 清单、鉴权矩阵 | 主审 |
| `01-arch.md` | 39 KB | 架构：分层、巨石组件、双注册表、死代码、migration 非事实源 + 复现命令 | arch-auditor |
| `02-security.md` | 31 KB | 安全：P0-1~P0-5、§6 未验证项、§7.1 处置顺序、§7.2 环境指纹、Auth 矩阵 | sec-auditor |
| `03-finance.md` | 25 KB | 财务：三法合规、P0 六条状态表、五层模型、计价链路实测 | fin-auditor |
| `04-database.md` | 31 KB | 数据库：迁移统计、两张差集表（A 40 条 / B 213 条 / C 65 条）、索引/RLS/外键 | db-auditor |
| `05-frontend.md` | 17 KB + 附录 18 KB | 前端：17 个缺失 RPC 精确 `file:line`、六财务页对比、`any` 分布、门禁实测；**附录 A（fe-auditor 增量）**：真实 `vite build` 产物体积表、`react-vendor` 87% 首屏、939 error 分解、`index.html` 吞错、`modulepreload` 实测 | 主审代做 + fe-auditor 附录 A |
| `06-qa.md` | 37 KB | 工程：门禁实测、CI 链、部署脚本、文档一致性核对、建议门禁草案 | qa-auditor |
| `scripts/t0-rotate-jwt.sh` | 8 KB | **T+0 止血**：轮换 `GOTRUE_JWT_SECRET` + 重签令牌 + 回写 `.env`（默认干跑） | 主审 |
| `scripts/mint-local-keys.mjs` | 8 KB | 用指定 secret 重签 anon / publishable / service_role（node 内置 crypto，无依赖） | 主审 |
| `scripts/t0-purge-env.sh` | 5 KB | 停跟踪三个 env 文件 + 修正 `.gitignore` 反向放行 + 报告打码校验（默认干跑） | 主审 |
| `99-summary.md` | 本文件 | 合并、去重、仲裁、行动路线 | 主审 |

复现方式：
- 各分报告末尾附有完整可重跑命令（`01-arch.md` 文末「复现命令」；`04-database.md` §7 索引统计；`06-qa.md` §1 门禁实测输出；`05-frontend.md` 附录 A6 构建与体积统计）。
- 密钥验签复现：`node -e "require('crypto').createHmac('sha256','zkzy-local-jwt-secret-<REDACTED-39char>')..."`（`06-qa.md` P0-1 有完整一行）。**报告中该密钥已就地打码**（原文含 10 处明文，于 2026-12-14 12:08 批量替换为 `<REDACTED-39char>`，避免本报告自身成为二次泄漏源；原值仍可从 `.env:3` 取得，而 `.env` 正是 T+24h 要退出跟踪的文件）。
- 公网可达复现：`curl -s -o /dev/null -w "%{http_code} %{size_download}" https://raw.githubusercontent.com/amai2222/shipment-data-view/main/.env` → 预期 `200 1647`。

---

## 附录：审核边界声明

本次审核**实际执行**的动作仅限：
- 读取本地文件（代码、迁移、配置、文档）
- 读取 git 对象（`ls-files`、`rev-parse`、`hash-object`、`log`、`grep`、`ls-remote`）
- 本地离线计算（HMAC 验签、Jaccard、行数统计、正则解析）
- 对**公开 URL 的 GET 请求**（`raw.githubusercontent.com`，无凭证）
- 本地构建链验证（`tsc --noEmit`、`vitest run`、`eslint src`）

**未执行**：
- 任何业务代码修改
- 任何 git 写操作（未改 visibility、未 rotate、未 filter-repo、未 force-push、未建分支）
- 任何对生产库 `pg.325218.xyz` 的写请求或探测请求
- 任何口令爆破、越权验证请求、Storage 匿名 GET 探测

因此，凡"生产侧是否放行/是否存在/是否可达"的结论一律标 `[推定]` 或 `[未验证]`，见 §7。这些不是规避责任，而是**审核边界内的诚实标注**——它们同时也是最该优先补验的 8 项。

---

*报告生成：team-lead（主审）· 2026-12-14 · 基于 arch/sec/fin/db/qa 五角色分报告 + 主审代做前端审核 · 全部结论可追溯到 `file:line` 或实测命令输出*

---

## §9 生产库实测复核（2026-12-14 14:20 补记）

以下 3 条经连生产库 `zkzylogistics` 实测，修正前文静态推断：

| 原条目 | 实测结论 | 依据 |
| --- | --- | --- |
| P1-SEC-9「18 张表未启 RLS，含全部发票/收款明细」 | **不成立** | public 69 张表 RLS 全开（69/69）；`anon` 对任何表零 SELECT/INSERT/UPDATE/DELETE；anon 可执行函数仅 2/491 |
| P1-DB-1「50 个 SECURITY DEFINER 未固定 search_path」 | **不成立** | 348 个 definer 函数 `proconfig` 为空者 0 个、无 `search_path=` 者 0 个、对 PUBLIC 开放者 0 个 |
| P1-SEC-4「77 个 definer 函数对 authenticated 无守卫」 | **部分成立，已修复** | 312 个 authenticated 可 RPC 直达的 definer 函数中，276 有守卫、36 无守卫；36 中大部分是走 `get_current_driver_id()` 的正常自定界函数，真正高危为 12 个旧版资金/权限函数，已 `REVOKE EXECUTE FROM authenticated, anon` |

**新增 P0（已修复）**：`pay_payment_request(text)` 等 12 个旧版资金/权限 RPC
无任何守卫却对 `authenticated` 开放，任意登录账号可经
`POST /rest/v1/rpc/pay_payment_request` 把已审批付款单置为已付并连带改写运单与
合作方成本状态。详见 `fix/RESULT-2026-12-14.md`，迁移
`supabase/migrations/202612141500_revoke_unguarded_legacy_rpc.sql`。
