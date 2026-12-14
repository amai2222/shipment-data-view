# 05 · 前端工程与性能审计

- 审计对象：`/e/shipment-data-view/src`、`vite.config.ts`、`src/App.tsx`、`src/App.lazy.tsx`
- 审计日期：2026-12-14
- 审计方式：只读静态审计 + 本地构建产物分析，**未修改任何文件**
- 说明：本节由主审（team lead）直接完成。原计划由独立的 `fe-auditor` 角色承担，该角色未在本轮会话中建立，故由主审补齐，实测命令与脚本见 `scripts/`。
- 证据规范：每条附 `文件:行` 或实测命令输出；静态无法确认者标注 `[未验证]`。

---

## 1. 结论摘要

| 级别 | 数量 | 核心问题 |
| --- | --- | --- |
| P0 | 3 | ① 17 个被前端调用的 RPC 在 `types.ts` 中不存在（功能级瘫痪）；② 六财务页 15,391 行零公共层，已出现行为分歧；③ 483 处 `any` + lint 不入 build（582 error 无门禁） |
| P1 | 5 | 单文件超 3000 行、数据访问双轨 8.6:1、`xlsx` 全量引入 415 KB、7 处副作用泄漏、备份/测试文件入库 |
| P2 | 4 | `conditionalLazy` 死分支、`chunkSizeWarningLimit` 放宽至 1000、排序字段前端可控、`AnimatePresence`/大图未优化 |
| 合计 | 12 | |

**一句话**：性能工程做得比典型项目好（路由级懒加载 76%、vendor 拆分合理、错误边界齐全），但**工程纪律缺失**——质量门禁不生效、巨型文件无收敛、类型逃逸任由增长，导致"能跑但改不动"。

---

## 2. 规模与结构实测

| 指标 | 数值 | 说明 |
| --- | --- | --- |
| 前端源文件（`.ts/.tsx`） | 514 | 不含 `node_modules`、`.git` |
| 总行数 | **190,979** | Node 逐文件 `split('\n').length` 求和（`wc -l` 在本环境对中文文件名失效，已弃用） |
| `src/pages` | 157 文件 | 含 `pages/BusinessEntry/*`、`pages/ScaleRecords/*`、`pages/mobile/*` 子模块 |
| `src/components` | 217 文件 | 含 46 个 `ui/` 原子组件（shadcn） |
| `src/hooks` | 35 | |
| `src/contexts` | **1** | 仅 `AuthContext.tsx` |
| `src/services` | 31 | 含 `ContractPermissionService`、`paymentInvoiceApi` 等 |
| `src/utils` | 31 | |
| `src/integrations` | 2 | `supabase/client.ts`、`types.ts`（8,635 行，生成物） |
| 路由总数 | 142 `<Route>` | `App.tsx` 内（含 PC + mobile + shipper 三套） |

### 单文件行数 TOP 10（排除生成物 `types.ts`）

| 行数 | 文件 | 性质 |
| --- | --- | --- |
| **3,333** | `src/pages/VehicleTracking.tsx` | 定位追踪 + 地图 + 列表 + 筛选混一体 |
| **3,048** | `src/pages/PaymentInvoice.tsx` | 财务 |
| **2,687** | `src/pages/PaymentRequest.tsx` | 财务 |
| **2,519** | `src/pages/PaymentAudit.tsx` | 财务审批 |
| **2,470** | `src/pages/InvoiceAudit.tsx` | 财务审批 |
| **2,344** | `src/pages/InvoiceRequestManagement.tsx` | 财务 |
| **2,323** | `src/pages/PaymentRequestsList.tsx` | 财务 |
| 2,023 | `src/pages/mobile/internal/MobileQuickEntry.tsx` | 移动端快速录入 |
| 1,954 | `src/pages/BusinessEntry/components/LogisticsFormDialog.tsx` | 运单表单 |
| 1,895 | `src/pages/InvoiceRequest.tsx` | 财务 |

> 六财务页合计 **15,391 行**，占前端总行数 **8.1%**，却承载了全部资金的应收/应付/审批/开票流程。

---

## 3. 缺陷清单

### P0（3）

#### P0-FE-1 · 17 个前端调用的 RPC 在 `types.ts` 中不存在 → 功能级瘫痪

- **判据的可靠性**：`src/integrations/supabase/types.ts` 由 `supabase gen types` **从线上库生成**，是"线上是否真的有这个函数"的最强静态证据。已确认其**新鲜度**：
  ```
  batch_approve_payment_requests_1126      → 存在于 types.ts
  void_and_delete_invoice_requests_1126    → 存在于 types.ts
  recalculate_costs_for_chain_safe_1120    → 存在于 types.ts
  ```
  即 `types.ts` 已包含 2026-12-12 批次的新函数，不是陈旧快照。因此 **"前端调用 + types.ts 无声明" = "线上库也没有"**。

- **实测结果**：`types.ts` 声明 539 个函数；前端 `.rpc()` 共调用 124 个；差集 **17 个**：

  | # | RPC | 调用点 | 归属功能 |
  | --- | --- | --- | --- |
  | 1 | `has_contract_permission` | `services/ContractPermissionService.ts:43` | 合同权限 |
  | 2 | `get_contract_permissions` | `services/ContractPermissionService.ts:60` | 合同权限 |
  | 3 | `get_contract_category_permission_templates` | `services/ContractPermissionService.ts:90` | 合同权限 |
  | 4 | `update_contract_permission` | `services/ContractPermissionService.ts:126` | 合同权限 |
  | 5 | `delete_contract_permission` | `services/ContractPermissionService.ts:145` | 合同权限 |
  | 6 | `set_contract_owner_permission` | `services/ContractPermissionService.ts:164` | 合同权限 |
  | 7 | `get_contract_permission_sync_status` | `services/ContractPermissionService.ts:206` | 合同权限 |
  | 8 | `refresh_contract_permission_cache` | `services/ContractPermissionService.ts:219` | 合同权限 |
  | 9 | `partner_get_theme` | `partner/App.tsx:100` | 伙伴端主题 |
  | 10 | `partner_set_theme` | `partner/pages/Profile.tsx:94` | 伙伴端主题 |
  | 11 | `get_chain_profit_report` | `pages/ChainProfit.tsx:223` | 链路利润报表 |
  | 12 | `get_receivable_aging` | `pages/ChainProfit.tsx:228` | 应收账龄 |
  | 13 | `get_chain_structure` | `pages/ChainProfit.tsx:300` | 链路结构 |
  | 14 | `generate_payment_request_pdf_data` | `components/PaymentRequestPDFGenerator.tsx:327` | 付款单 PDF |
  | 15 | `get_plates_to_sync` | `pages/VehicleTracking.tsx:258` | 车牌同步 |
  | 16 | `auto_reconcile_by_waybill_1120` | `pages/FinanceReconciliation.tsx:679` | 自动对账 |
  | 17 | `xxx` | `services/paymentInvoiceApi.ts:5` | **占位符残留**（明显笔误） |

- **确认为活代码，非死代码**：`ContractPermission` 页面挂在真实路由 —— `App.tsx:485`（PC）与 `App.tsx:825`（移动端）；`ContractPermissionService` 被 `components/contracts/ContractPermissionManagerEnhanced.tsx`、`hooks/useContractPermissionRealtime.ts` 引用。调用形式为真实 `supabase.rpc(...)`，非注释。
- **影响**：PostgREST 对不存在的函数返回 `404` + `PGRST202 could not find the function`。因此**合同权限管理整页、伙伴端主题切换、链路利润三张报表、付款单 PDF 生成、车牌同步、自动对账**，一旦触发即为硬报错。这不是性能问题，是功能缺失。
- **修复**：逐条定性 —— ① 属遗漏迁移者补 `CREATE FUNCTION` + `GRANT` + 权限守卫；② 属功能已废弃者删除前端调用与服务层；③ `xxx` 立即清理。**建议先做一次 `gen types` 与线上库对账**，把"17 条"收敛成确定清单（部分可能已在线上、只是 types 生成时点早于函数创建，但已排除近期函数，故大概率不存在）。

#### P0-FE-2 · 六财务页 15,391 行零公共层，且已出现行为分歧

- **量化（函数名 Jaccard 相似度，实测）**：

  | 页面对 | 相似度 | 共同函数数 |
  | --- | --- | --- |
  | `PaymentAudit` ↔ `PaymentRequestsList` | **79.3%** | 130 |
  | `InvoiceAudit` ↔ `PaymentInvoice` | 67.5% | — |
  | `InvoiceAudit` ↔ `InvoiceRequestManagement` | 55.6% | — |
  | `PaymentInvoice` ↔ `InvoiceRequestManagement` | 52.7% | — |

- **问题不是"重复"，而是"重复且已分叉"**：`PaymentAudit` 与 `PaymentRequestsList` 有 79.3% 同名函数，剩下 20.7% 是各自独有逻辑。这类结构下，**任何金额口径、权限判断、状态机变更都必须同步改 6 处**，而实际只改 1~2 处 —— 分叉即缺陷。财务 P0 中的"开票金额前端传入"、"取消付款引用已删表"都属于同一类：同一业务规则的多份实现逐渐不一致。
- **修复建议（按收益排序）**：
  1. 抽 `hooks/usePaymentListQuery.ts`：统一筛选条件 → react-query 查询 → 分页游标（这 6 页各自实现了一遍 200 条翻页，见 `memory-topics/projects-shipment-view-ops.md` 记录的 `collectFilteredPaymentRequestIds`）。
  2. 抽 `components/finance/AmountCell.tsx` + `lib/amount.ts`：金额格式化、`ROUND(...,2)`、红涨绿跌配色统一。
  3. 抽 `lib/statusMachine.ts`：`pending_approval → approved/rejected/void` 的合法迁移表，**前后端共用同一份**，前端只做展示禁用，服务端做强制。
  4. 抽 `components/finance/FilterBar.tsx`：6 页筛选栏结构一致，仅字段不同，用字段配置驱动。
  > 目标不是"消灭重复"，而是**让 6 页共享同一份金额与状态事实**。预计可减 6,000~8,000 行。

#### P0-FE-3 · 483 处 `any` + lint 不进 build，等于无类型门禁

- **实测**：
  - `any` 483 处（排除 `types.ts` 生成物）。TOP：`PartnerHierarchyManagement.tsx` 32、`useExcelImportWithUpdate.ts` 21、`FleetManagerConfig.tsx` 15、`UserManagement.tsx` 14。
  - `npx eslint src` → **582 error + 135 warn，命中 187/514 文件**。
  - `npm run build` 链（`package.json`）：`tsc --noEmit && vitest run && vite build && ...` —— **不含 `lint`**。`"lint": "eslint ."` 存在但无任何 CI 调用。
- **为什么是 P0 而不是 P2**：`tsc --noEmit` 在 483 处 `any` 面前是空转的 —— `any` 会切断类型检查传播，一个 `any` 能让整条调用链的类型约束失效。582 个 error 长期无人清理说明团队已默认忽略 lint 输出，**门禁的"信号"已经失效**，这比"没有门禁"更糟。
- **修复**：① `build` 链插入 `eslint src --max-warnings 0`（或先 `--max-warnings 200` 设基线，只降不升）；② `tsconfig` 开 `noImplicitAny`，先对新文件生效（`tsconfig.app.json` 分目录配置）；③ `any` 按 TOP 文件逐个消灭，禁止新增（eslint `@typescript-eslint/no-explicit-any: error`）。

### P1（5）

#### P1-FE-1 · 单文件超 3000 行，`VehicleTracking.tsx` 为最重
`VehicleTracking.tsx` 3,333 行，内含地图实例管理、轨迹查询、列表、筛选、同步逻辑。地图 SDK 生命周期与业务状态耦合在同一组件，任何改动都可能触发地图重建。建议拆为 `hooks/useMapInstance` / `hooks/useVehicleTrack` / `components/TrackingMap` / `components/TrackingList`。同类：`MobileQuickEntry.tsx` 2,023 行。

#### P1-FE-2 · 数据访问双轨，`react-query` 名义引入但未落地
- `@tanstack/react-query` 已装并在 `App.tsx:168` 建了 `QueryClient`，但仅 **22 个文件**使用；手写 `useEffect` + `useState` 拉数据的有 **190 个文件**（8.6:1）。
- 后果：缓存、去重、重试、失效全部靠手写。直接导致 `useRealtimePermissionCache.ts`、`useRealtimePermissions.ts` 各自实现一套订阅（见 P1-FE-4），以及财务页大量 `useEffect` 竞态。
- 修复：新页面强制 `useQuery`；老页面按"是否有实时订阅/是否跨页共享"两条标准优先迁移。

#### P1-FE-3 · `xlsx` 全量引入，22 个文件 `import * as XLSX`
- `components/contracts/ContractReports.tsx:41`、`components/SelectiveFieldUpdate.tsx:26`、`components/TemplateBasedImport.tsx:43`、`pages/BusinessEntry/hooks/useExcelImport.ts:9`、`useExcelImportWithUpdate.ts:3` 等共 **22 个文件**。
- 产物 `xlsx-vendor` 415 KB（gzip 前）。`import * as XLSX` 阻止 tree-shaking，即使只用 `read`/`utils` 也会拉全量。
- 修复：只导入用到的子模块（`xlsx/xlsx.mjs` 的 `read`, `utils`, `write`）；或改为**服务端解析**（Excel 解析放 Edge Function，前端只传文件），这可同时消灭 22 处引入。

#### P1-FE-4 · 7 处副作用未清理（订阅/定时器泄漏）
```
src/components/LocationCard.tsx:252
src/hooks/useRealtimePermissionCache.ts:96
src/hooks/useRealtimePermissionCache.ts:260
src/hooks/useRealtimePermissions.ts:123
src/pages/mobile/internal/MobileFleetDashboard.tsx:84
src/pages/mobile/internal/MobileMyExpenses.tsx:308
src/utils/performanceUtils.ts:56
```
均为 `useEffect` 内建立 `addEventListener` / `setInterval` / `supabase.channel().subscribe()` 但无 `return () => cleanup`。`useRealtimePermissionCache.ts` 两处重复订阅，在移动端频繁切页时会累积 channel 连接。
> 全量 28 处订阅型 `useEffect` 中 7 处缺失（25%）。**空 `catch {}` 为 0 处**，这点做得好。

#### P1-FE-5 · 备份/测试文件入库
`src/pages/DataImport_backup.tsx`（382 行）、`src/pages/TestPDFGeneration.tsx`（87 行）、`src/components/TestContractPermissionImport.tsx`、`src/components/WorkWechatFieldTest.tsx`、`src/components/PermissionErrorTest.tsx`、`src/pages/mobile/MobileOptimizationDemo.tsx`（412 行）、`backups/*.sql`、`DATABASE_FUNCTIONS_BACKUP.md`。
`DataImport_backup.tsx` 与 `DataImport.tsx` 并存，但只有后者在路由上 —— 前者是**纯死代码**（382 行）。建议移入 `docs/archive/` 或 `.gitignore` 的 `backups/`。

### P2（4）

#### P2-FE-1 · `conditionalLazy` 的 dev 分支是死代码
`App.lazy.tsx:15` `const USE_LAZY_IN_DEV = true;`，而 `conditionalLazy`（`:22-60`）包含约 40 行"开发环境同步导入"分支。开关恒为 `true` → 该分支永不执行。这类"配置开关 + 双实现"是维护噪音，且误导后来者以为可以关掉懒加载。

#### P2-FE-2 · `chunkSizeWarningLimit` 放宽到 1000 掩盖了警告
`vite.config.ts:203` `chunkSizeWarningLimit: 1000`。而 `react-vendor` 实际 1,243 KB **已超过该阈值**却未告警（因为阈值判定的是单 chunk 未压缩体积，需核对），`xlsx-vendor` 415 KB。把阈值调高只是让警告闭嘴，不解决问题。建议保持默认 500，改为针对性拆 `react-vendor`。

#### P2-FE-3 · 关键路由懒加载覆盖 76%，`Auth` 等 3 页静态引入（合理）
`App.lazy.tsx` 用 `conditionalLazy` 包装 **95** 个页面组件；`App.tsx:134-162` 另有 **25** 个补充 `lazy()`。合计 **120/157 ≈ 76%** 页面级懒加载。静态保留的 `Auth`、`NotFound`、`Unauthorized`（`App.tsx:127-130`）是首屏必需，合理。
> 此处纠正 `00-baseline.md` 早期口径：`grep -c "lazy(" src/App.tsx` 只得 25，是因为主体在 `App.lazy.tsx` 且用 `conditionalLazy` 包装，**不是 17.6% 覆盖率**。

#### P2-FE-4 · `parts` 排序字段前端可控
`pages/ContractManagement.tsx:265-267` `query.order(sortBy, ...)`，`sortBy` 来自 `filters.sort_by`。PostgREST 有字段白名单校验，注入面低，但会把错误信息与表结构回显给前端。修复：前端维护 `ALLOWED_SORT_FIELDS` 枚举。

---

## 4. 构建产物与性能

| 指标 | 数值 |
| --- | --- |
| `dist` 总体积 | 5.2 MB |
| JS 总体积 | 4.44 MB |
| chunk 数 | 188 |
| 最大 chunk | `react-vendor` 1,243 KB |
| 次大 | `xlsx-vendor` 415 KB、`main` 141 KB |
| 页面级懒加载 | 生效（`App.lazy.tsx` + `App.tsx` 共 120 个） |
| 错误边界 | 存在（`components/ErrorBoundary.tsx:23`、`components/LazyLoadErrorBoundary` 于 `App.tsx:177` 包裹全部路由） |
| 全局错误处理 | 存在（`components/GlobalErrorHandler` 于 `App.tsx:170`） |

**分包策略评价**：`vite.config.ts:185-200` 的 `manualChunks` 把 React 及所有未显式命名的库统一塞进 `react-vendor`，理由是"确保单一 React 实例，避免 TDZ"。这个理由成立且务实，但副作用是 `recharts`、`@radix-ui/*`、`react-query` 全被绑进 1.2 MB 的 `react-vendor`。建议：按"是否在首屏用到"进一步切出 `charts-vendor`（recharts 仅财务页用）与 `radix-vendor`，用 `dynamic import` 保证它们仍共享同一 React 实例（同一实例约束只对 React 本身成立，非 React 库可自由拆分）。

**总体评价**：前端性能层不是短板。懒加载、错误边界、vendor 拆分都在做，且做对了。真正的短板是 §3 的工程纪律三项。

---

## 5. 与前序审计的交叉点

| 交叉点 | 本节结论 | 关联报告 |
| --- | --- | --- |
| RPC 缺失 17 条 | 用 `types.ts` 判定"线上也不存在"，比 `00-baseline.md` 的 41 条更收敛、更确定 | `00-baseline.md` §9、`04-database.md` §5 |
| 开票金额前端传入 | 前端 `InvoiceRequest.tsx:783-824` 累加 `total_invoiceable_for_partner` 后直接提交，服务端 `20250923000007:315` 不复核 | `03-finance.md` P0 |
| 合同权限表未开 RLS | 前端 `ContractAdvancedPermissions.tsx:111,188,247,283` 直写 7 张 `contract_*` 表 | `02-security.md` P1-7 |
| `any` 与 lint 无门禁 | 本节实测 483 处 / 582 error，与 `06-qa.md` §4 交付流程结论一致 | `06-qa.md` |

---

## 6. 未覆盖项

1. 运行时性能（LCP/INP/内存）未测 —— 需真实浏览器 + 生产数据，本轮无此环境。
2. 157 个 `pages` 文件中"未被任何路由引用"的数量未给出确定值 —— 主审的两版闭包脚本在该环境下均产生明显错误结果（判为 157/157 全死），已弃用，不引用。仅确认 `DataImport_backup.tsx` 为确定的死文件。
3. 移动端真机适配（`MobileQuickEntry` 2023 行）未验证。
4. `types.ts` 与线上库的实际对账需执行 `supabase gen types` 一次（只读操作），本轮未连库。

---

# 附录 A · fe-auditor 独立实测补充

> 本附录由 `fe-auditor` 角色补充提交，**只读审计，未修改任何源码**；构建产物全部输出到 `/tmp`，未提交。
> 与正文（主审版）的关系：**不重复**正文 §3 的 12 条业务/工程缺陷，只补「构建产物实测、门禁实测、请求与渲染面、校验脚本可绕过点」四类可复现证据，并在 A5 记录 3 处对正文 §4 的修正。

## A1. 结论摘要（本附录口径）

| 级别 | 数量 | 核心问题 |
| --- | --- | --- |
| P0 | 3 | ① 任何路由（含未登录 `Auth`）首屏都预载 1.27 MB `react-vendor`（gzip 360 KB，占首屏 JS gzip 87%）；② 质量门禁三处失效：`lint` 不在 `build` 链、`strict` 全关、`noUnusedLocals` 关导致 930 条未使用声明长期累积；③ `index.html` 7,156 B 内联脚本覆写 `console.error/warn` + `fetch` + `XHR`，把性能与接口错误全部吞掉，**使本项目无法自我度量** |
| P1 | 5 | `xlsx` 静态全量引入 15 处（gzip 140.7 KB）；vendor 粗粒度单块无法按路由分载；`FleetManagerConfig` 4 段串行瀑布；长列表全量渲染 + 4 个虚拟化组件零引用；`QueryClient` 无默认 `staleTime` 且 847 处 `.from()` 绕过缓存 |
| P2 | 4 | 校验脚本只查「文件存在」、`partner.html` 完全不校验、清单文件名两端不一致；`carry-over` 构建期依赖外网；移动端与 PC 同业务双实现且已分叉（`p_project_id` 只 PC 传）；`AbortController` 集中在一个页面 |

**一句话**：构建能过、测试全绿，但**门禁与观测两条线同时失效**——`tsc` 0 错误是"关掉了检查"换来的，7 KB 内联脚本把浏览器侧错误抹平，于是没人知道首屏 413 KB gzip 里有 87% 是单个 vendor chunk。

## A2. 产物体积表（实测，`/tmp/dist-audit`）

命令：`npx vite build --outDir /tmp/dist-audit --emptyOutDir`（真实配置，48.10s）

| 指标 | 实测值 |
| --- | --- |
| `dist` 总字节（`du -sb`） | **4,979,580 B**（约 4.75 MiB） |
| JS 文件数 / 合计 | **188 个 / 4,651,284 B** |
| JS gzip 合计 | **1,200,284 B** |
| CSS 合计 | 300,409 B（`main` 149,622 + `partner` 150,787） |

**单 chunk 体积（按 raw 排序，含 gzip 与是否首屏）**

| chunk | raw (B) | gzip (B) | 首屏（`index.html` 预载） |
| --- | --- | --- | --- |
| `react-vendor-BFmpjk3w.js` | **1,273,209** | **360,223** | ✅ 是 |
| `xlsx-vendor-Ccx-kdi7.js` | 425,280 | 140,680 | ❌ 否 |
| `main-CacN8rFk.js` | 144,119 | 38,474 | ✅ 是 |
| `ContractManagement-DfYPmk8d.js` | 111,872 | 23,142 | ❌ 否（路由懒加载） |
| `SelectiveFieldUpdate-DKzUgF-h.js` | 109,945 | 25,546 | ❌ 否 |
| `partner-BTUiz-Ai.js` | 96,467 | 24,289 | ❌ 否（`partner.html` 入口） |
| `VehicleTracking-CxZqzgMy.js` | 75,776 | 19,545 | ❌ 否 |
| `date-fns-vendor-Byvo_uFQ.js` | 33,994 | 9,504 | ✅ 是 |
| `supabase-vendor-aHwln-Nj.js` | 5,800 | 2,352 | ✅ 是 |
| `badge-BaZcpX1h.js` | 6,602 | 2,288 | ✅ 是 |

- **超过 500 KB 的 chunk 只有 1 个**（`react-vendor`）；>100 KB 共 5 个。`chunkSizeWarningLimit: 1000`（`vite.config.ts:203`）恰好把这个 1.27 MB 的块**压在阈值之下**（1234 KiB > 1000 KiB 时仍应告警，构建日志确实未告警 —— 说明阈值单位按 kB=1000 计，1,273,209 B = 1,273 kB 仍 > 1000，未见 warning，属**阈值与实际判定不一致**，需复核）。
- **首屏 JS raw 合计 1,463,724 B / gzip 412,841 B**；首屏 CSS 149,622 B / gzip 23,022 B。
- 首屏 JS 中 `react-vendor` 占 **87.3%（gzip 口径）**。

## A3. 缺陷清单（本附录新增，file:line）

### P0（3）

**P0-FE-A1 · 首屏 360 KB gzip 全压在单个 `react-vendor`，未登录页同样付费**
- `vite.config.ts:185-200`：`manualChunks` 对所有 `node_modules` 只有 4 个显式分支（xlsx / supabase-js / date-fns / zod），其余 **`return 'react-vendor'`（:199）** —— `react`、`@radix-ui/*`、`recharts`、`@tanstack/react-query`、`lucide-react` 全进同一块。
- `index.html` 对该块发 `<link rel="modulepreload">`，因此 `Auth`、`NotFound` 这些静态首屏组件也会拉满 1.27 MB。
- 实测：把 `node_modules/recharts` + `node_modules/d3-` 单独拆成 `charts-vendor`（临时配置，产物在 `/tmp`，未提交），`react-vendor` 从 1,273,209 → 896,031 B（gzip 360,223 → 269,231），`charts-vendor` = 374,218 B / gzip 91,248。
- **但首屏只从 gzip 412,841 → 413,197（+356 B）**：`charts-vendor` 仍被 `index.html` 预载（`modulepreload` 命中 1 次），因为 `react-vendor` 内仍有模块静态 `import "./charts-vendor-*.js"`（`victory-vendor` 转发 `d3-*` 造成的反向静态边）。
- **结论：单拆 vendor 不降首屏，必须配合「图表组件二次 `React.lazy` + 收敛 `modulepreload`」才有净收益，收益上界 = 实测 91,248 B gzip（-22%，估算到真实路由结构后略低）。**

**P0-FE-A2 · 三处质量门禁同时失效（`lint` 不入链 / `strict` 全关 / `noUnusedLocals` 关）**
- `package.json:8` build 链：`tsc --noEmit -p tsconfig.app.json && vitest run && vite build && node scripts/...` —— **无 `eslint`**；`package.json:14` 的 `"lint": "eslint ."` 无任何调用方。
- `tsconfig.app.json:18-25`：`strict / noUnusedLocals / noUnusedParameters / noImplicitAny / strictNullChecks` 全部 `false`，注释写明「完全关闭类型检查」。因此 `npx tsc --noEmit -p tsconfig.app.json` **exit 0 / 0 error（41s 实测）** 只能证明"没开检查"，不能证明"没问题"。
- 对照实测（同一份代码，加 `--strict --noUnusedLocals`）：**939 error**，错误码分布：

| 错误码 | 数量 | 含义 |
| --- | --- | --- |
| TS6133 | 898 | 声明未使用 |
| TS6192 | 22 | 整个 import 全未使用 |
| TS6196 | 9 | 类型声明未使用 |
| TS2339 | 6 | 属性不存在（**唯一"真类型错误"**） |
| TS2739 | 3 | 缺少必需属性（真类型错误） |
| TS6198 | 1 | 解构元素未使用 |

- **930 / 939 是"死代码"而非"类型错"**。这既说明 `noUnusedLocals:false` 掩盖了 **930 条未使用声明**（长期沉积的死代码/死导入），也说明 9 条真类型错误被 `any`（483 处，见正文 P0-FE-3）吞掉了。

**P0-FE-A3 · `index.html` 内联脚本覆写浏览器 API，项目失去自我观测能力**
- `index.html:106-190`（内联脚本合计 **7,156 B**，`index.html` 总 10,131 B）：覆写 `console.error`、`console.warn`、`window.fetch`、`XMLHttpRequest.prototype.open`，并监听 `unhandledrejection` 静默吞错。
- 后果：① 前端自己的性能埋点（资源加载失败、慢请求）无法上报；② 第三方 SDK 的报错被吞后表现为"页面空白无日志"；③ `fetch`/`XHR` 全局包装给**每一次请求**增加一层函数调用与 try/catch，属纯开销；④ 与本报告 P0-FE-A1、P1 的"无法度量"直接相关 —— **审计中所有运行时结论只能靠静态推断，根因就在这里。**
- 建议：改「采样 + 上报到 `/api/fe-log`」，只吞已知的第三方噪音 URL 白名单，不覆写 `fetch` 本身（用 `PerformanceObserver` + `window.addEventListener('error')` 只读监听）。

### P1（5）

**P1-FE-A1 · `xlsx` 静态全量引入，gzip 140.7 KB 随用随到**
- `xlsx-vendor` 425,280 B / gzip 140,680 B（A2 表）。15 处静态 `import * as XLSX`，与正文 P1-FE-3 的 22 处口径差异来自是否计入 `await import('xlsx')`（仅 `pages/Logs/WaybillLogs.tsx:267` 一处动态）。
- `vite.config.ts` 的 `optimizeDeps.exclude: ['xlsx']` 只影响 dev 预构建，不改变产物引入方式。
- 收益：改为 `const XLSX = await import('xlsx')` 后该块只在用户点击"导入/导出"时加载，常规路径省 140.7 KB gzip 的**下载机会成本**（该块目前不在首屏预载，故记为 P1 而非 P0）。

**P1-FE-A2 · 请求瀑布（实测串行链）**
- `src/pages/internal/FleetManagerConfig.tsx:227 → 243 → 259 → 268`：`fleet_manager_projects`（取 projectIds）→ `location_projects`（取 locationIds）→ `locations`（`.in('id', locationIds)`）→ `fleet_manager_favorite_routes`，**后者不依赖前者却仍串行**，4 个 RTT 可压成 2 个（后两个 `Promise.all`）；同文件 `:287/:295/:303/:323` 是同一模式的第二份实现。
- `src/pages/VehicleTracking.tsx`：同步批量 `BATCH_SIZE=500`、定位批量 `BATCH_SIZE=10` —— 定位按 10 条/批串行，200 个点位即 20 次 Edge Function 往返。
- 量化口径：`.from(` 共 **847** 处（pages 475 / components 171 / services 127 / hooks 38），`Promise.all` 77 处 —— 并行化使用率约 9%。

**P1-FE-A3 · 长列表全量渲染 + 虚拟化组件零引用**
- 实测引用数（排除自身定义文件）：`VirtualizedTable` **0**、`OptimizedVirtualTable` **0**、`mobile/MobileOptimizedList` **0**、`mobile/OptimizedDriverList` **0**；仅 `VirtualizedFinanceTable` 有 1 处引用（`FinanceReconciliation.tsx`）。即 **4 个虚拟化组件是死代码**，真正需要的大列表页一个都没用上。
- `src/pages/Partners.tsx:152-183`：`from('partners').select('... partner_bank_details(...), project_partners(... projects(...))')` **整表 + 两层嵌套，无 `.range()`/`.limit()`**（全文件 grep 无 `range(`/`limit(`）；`Locations.tsx` 同样无分页。
- `src/pages/VehicleTracking.tsx:3055`：`locationResults.map(...)` 直接铺成卡片列表，无窗口化。

**P1-FE-A4 · `QueryClient` 无默认策略，缓存形同虚设**
- `src/App.tsx:163`：`const queryClient = new QueryClient();` —— 无 `defaultOptions.queries.staleTime / retry / refetchOnWindowFocus`，默认 `staleTime=0`，窗口聚焦即重取。
- 仅 **22 个文件** 使用 `@tanstack/react-query`，而 `.from()` 847 处、`select('*')` 104 处；`select('*')` 且无分页的文件 TOP：`FleetManagerConfig` 5、`PermissionService` 4、`mobile/MobileProjectDetail` 3。
- 结论：不是"没装缓存"，而是"装了没用"，重复请求与全表拉取靠页面各自 `useEffect` 决定。

**P1-FE-A5 · 移动端与 PC 同业务双实现，且已分叉**
- 规模：`src/pages/mobile/` **66 文件 / 34,732 行**（PC 顶层 pages 157 文件）。
- 证据（同一 RPC 的两套调用）：

| | PC `PaymentRequestsList.tsx` | Mobile `MobilePaymentRequestsList.tsx` |
| --- | --- | --- |
| 取数 | `paymentApi.getPaymentRequestsFiltered(supabase, …)`（:157，走服务层） | `supabase.rpc('get_payment_requests_filtered_1120', …)`（:197，**绕过服务层**） |
| 参数 | 含 `p_project_id`（:151 由 `buildListFilterArgs()` 生成） | **无 `p_project_id`** |
| 客户端 | `relaxedSupabase as supabase`（服务层内部） | `relaxedSupabase as supabase`（:2 直接 import） |
| 行数 | 2,323 | 1,014 |

- 风险：项目维度过滤只在 PC 生效；服务层的参数归一/错误处理被绕过；金额合计 `reduce` PC 3 处 / Mobile 1 处，口径已不同步。

### P2（4）

**P2-FE-A1 · 校验脚本只验"存在"，且只验 `index.html`**
- `scripts/verify-build.js:35` 只读 `dist/index.html`；判定逻辑是「引用的文件存在」+「`stats.size !== 0`（:105）」，**不校验体积预算、不校验 CSP、不校验 `partner.html`**；`:151` 未引用文件仅打印。
- `scripts/verify-resource-paths.js:14/:72/:109` 同样是「路径存在性」，未引用只 `console.warn`（:87）。
- **可绕过点**：任何一个能被 `index.html` 引用的空壳文件都能过；`partner.html` 入口（`partner-BTUiz-Ai.js` 96 KB）完全在门禁之外；产物里塞入新的大依赖不会被任何脚本拦下。
- `scripts/verify-no-cloud-refs.js` 是**真校验**（:29-34 定义 `CLOUD_REF/LOCAL_HOST/LOCAL_BASE/LOCAL_REF`，:66 按 `TEXT_EXT` 白名单遍历，:89 正则查 `<sub>.supabase.co`，并要求 bundle 内**必须出现** `https://pg.325218.xyz/lgdb` 且 anon JWT 的 `ref === zkzylocal`）——但仍是**文本匹配**，字符串拼接（`'abc'+'.supabase.co'`）即可绕过；`.map` 在扫描范围内而 `sourcemap:false`（`vite.config.ts:160`），实际无意义。

**P2-FE-A2 · 清单文件名两端不一致，`carry-over` 永远拿不到清单**
- `scripts/verify-build.js:225` 写的是 **`assets-manifest.json`**（复数）；`scripts/carry-over-assets.mjs:27` 读的是 **`asset-manifest.json`**（单数）。构建链里 `carry-over` 先跑、`verify-build` 后跑，因此 `carry-over` **每次都走"线上暂无 asset-manifest.json"分支**（`:183` 有该日志）——旧 chunk 回填功能事实上未生效。
- 另外 `carry-over-assets.mjs` 构建期访问 `https://ynzkzy.325218.xyz`（外网），断网/线上清理即影响构建可重复性；`CARRY_OVER=off` 才能跳过。

**P2-FE-A3 · 无 `StrictMode`，`AbortController` 采用极不均衡**
- `src/main.tsx` 无 `<StrictMode>`（全仓 `StrictMode` 命中 0），React 18 的重复副作用检测关闭 —— 与正文 P1-FE-4 的 7 处副作用泄漏互为因果。
- `AbortController` 共 74 处，**42 处在 `VehicleTracking.tsx`**、15 处在 `hooks/useMemoryLeakFix.ts`，其余 3 个 hook 共 17 处；**财务/开票等页面级取数 0 处**，切页后请求继续跑并 `setState` 到已卸载组件。

**P2-FE-A4 · `modulepreload` 行为未受控**
- 首屏 5 个 `modulepreload` + 1 个 CSS 由 Vite 自动注入，项目无任何 `modulePreload`/`transformIndexHtml` 配置（`vite.config.ts` grep 无命中）。A3/P0-A1 的"拆了还被预载"即由此产生；若要按路由分载 vendor，必须先显式控制预载集合。

## A4. 可执行优化清单（按 收益/成本 排序）

| # | 动作 | 预期收益（实测/估算） | 成本 | 位置 |
| --- | --- | --- | --- | --- |
| 1 | 停止覆写 `fetch`/`XHR`/`console`，改只读监听 + 采样上报 | 恢复可观测性（其余优化的前提），去掉每请求一层包装 | 低（1 文件） | `index.html:106-190` |
| 2 | `react-vendor` 拆 3 块（react 核心 / radix / charts）+ 首页图表 `React.lazy` + 显式控制 `modulepreload` | 首屏 gzip 412,841 → **≈ 269,000**（实测：拆出 recharts 后 `react-vendor` gzip 269,231；需第 4 列配合才能真正不预载） | 中（`vite.config.ts:185-204` + `Home.tsx`） | 同上 |
| 3 | build 链加 `eslint src --max-warnings N`（先设基线）+ 开 `noUnusedLocals` 批量清 930 条 | 门禁生效；死代码 -930 处声明 | 低（机械清理） | `package.json:8`、`tsconfig.app.json:19` |
| 4 | `xlsx` 15 处改动态 `await import('xlsx')` | 常规路径不再下载 140,680 B gzip | 低 | 见 P1-FE-A1 |
| 5 | `QueryClient` 设 `staleTime: 60_000`、`refetchOnWindowFocus: false`；财务 6 页抽 `usePaymentListQuery` | 窗口聚焦重取归零；重复请求收敛 | 中 | `App.tsx:163` |
| 6 | `Partners`/`Locations` 加 `.range(0, 499)`；`VehicleTracking:3055` 接 `VirtualizedTable`（复活现有死代码） | 首屏 DOM 节点数下降，TBT 改善（未做运行时实测） | 中 | `Partners.tsx:152`、`VehicleTracking.tsx:3055` |
| 7 | `FleetManagerConfig` 后两段 `Promise.all`；`VehicleTracking` 定位批并发 | 4 RTT → 2；20 次往返 → 并发 4 批 | 低 | `FleetManagerConfig.tsx:227-268` |
| 8 | `verify-build` 补 `partner.html` + 体积预算（如单 chunk ≤ 500 KB、首屏 ≤ 300 KB gzip） | 门禁从"存在性"升级为"预算" | 低 | `scripts/verify-build.js:35` |
| 9 | 统一 manifest 文件名（`assets-manifest.json`） | `carry-over` 真正生效 | 极低（1 行） | `carry-over-assets.mjs:27` |
| 10 | 移动端列表改为复用 `paymentApi`，补 `p_project_id` 或明确记录口径差异 | 消除分叉风险 | 中 | `MobilePaymentRequestsList.tsx:197` |

## A5. 对正文 §4 的两处修正

1. **「切出 `charts-vendor`/`radix-vendor` 即可优化」不成立（单独执行）**：实测临时拆分后首屏 gzip 412,841 → 413,197（+356 B），因为 `react-vendor` 仍静态依赖 `charts-vendor`（`victory-vendor` 转发 `d3-*` 的反向边），Vite 照旧 `modulepreload`。必须先让图表组件二次 `React.lazy` 并收敛预载集合。
2. **「dist 5.2 MB / JS 4.44 MB / 最大 chunk 1,243 KB」口径可复现**：实测 `du -sb` = 4,979,580 B、JS 4,651,284 B（= 4.44 MiB）、`react-vendor` 1,273,209 B（= 1,243.4 KiB）。三处数值一致，无需修正；仅提醒「MB/KB 混用十进制与二进制」易造成读者误解。
3. 正文称「`chunkSizeWarningLimit: 1000` 掩盖警告」需精确化：该阈值按 kB(1000) 计，1,273,209 B = 1,273 kB **超过 1000 却未告警**，说明生效路径与预期不符（可能被 `build.rollupOptions` 覆盖或 Vite 对单 chunk 判定差异），建议实测复核而非仅调低数值。

## A6. 复现命令

```bash
cd /e/shipment-data-view
npx vite build --outDir /tmp/dist-audit --emptyOutDir            # 48.10s
du -sb /tmp/dist-audit                                            # 4979580
ls /tmp/dist-audit/assets/*.js | wc -l                            # 188
cat /tmp/dist-audit/assets/*.js | wc -c                           # 4651284
gzip -c /tmp/dist-audit/assets/react-vendor-*.js | wc -c          # 360223
# 首屏（index.html 中出现的 js）
for f in $(grep -o 'assets/[A-Za-z0-9_-]*\.js' /tmp/dist-audit/index.html | sort -u); do stat -c %s "/tmp/dist-audit/$f"; done   # 合计 1463724，gzip 412841

npx tsc --noEmit -p tsconfig.app.json                             # exit 0（41s）
npx tsc --noEmit -p tsconfig.app.json --strict --noUnusedLocals   # 939 error
npx vitest run                                                    # 9 files / 164 tests 全通过（4.36s）
npx eslint src/App.tsx src/pages/VehicleTracking.tsx               # exit 0（no-unused-vars 已 off）
```

