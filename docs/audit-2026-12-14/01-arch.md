# 01 — 架构与可维护性审核

> 审核人：arch-auditor ｜ 时间：2026-12-14 ｜ 仓库 HEAD `0bc0f3f5` ｜ 只读审核，未改动任何源码
> 所有数字均来自本机真实命令输出，命令见文末「复现命令」。无法静态判定的一律标注 `[未验证]`。

---

## 0. 结论摘要

1. **六个财务页确认仍为复制粘贴产物，且已发生"复制后各自演化"的逻辑漂移**——源码注释直接写明（`src/pages/InvoiceAudit.tsx:2`、`src/pages/PaymentInvoice.tsx:2`「完全复制自PaymentAudit」），三组页面**非空行相同率 76%–78%**，同一函数（如 `generatePartnerTable`、`handleBatchApprove`）在两处已被独立改到**排序规则/键名不一致**。这是本次审核最严重的问题，因为它不是"冗余"，而是**同一业务在两处按不同规则运行**，财务出表存在不一致风险。
2. **`types.ts` 8634 行的生成类型形同虚设**：`src/lib/supabase-helpers.ts:7` 一行 `export const relaxedSupabase = supabase as any;`，被 **185 个文件**引用（其中 175 个以 `relaxedSupabase as supabase` 别名导入），只有 33 处仍用类型化 client。`tsc --noEmit` 的 0 错误是假象——**约 1/3 源码的数据库访问不受编译期检查**。
3. **3 个巨石组件职责混杂**：`VehicleTracking.tsx`(3332)、`PaymentInvoice.tsx`(3047)、`PaymentRequest.tsx`(2686) 每个承担 8–10 项职责，单个组件逻辑段 1000–1500 行、渲染 JSX 段占全文件 32%–42%。
4. **懒加载存在"双注册表"**：`App.lazy.tsx` 注册 95 个 + `App.tsx:134-161` 内联 25 个，共 120 个懒加载组件分散两处；路由本身无重复、`Suspense` 覆盖完整，但双注册表是新增页面易漏/易重注册的隐患。
5. **数据获取以手写 `useEffect` 为主（221 文件）而非 react-query（22 文件）**，全仓库仅 5 个文件用 `AbortController`、1 个用取消标志防竞态；`PaymentAudit` 手动调用刷新函数 **13 次**；`QueryClient` 无 `defaultOptions`（`App.tsx:163`），全局 `staleTime=0` + 窗口聚焦重取。
6. **确认死代码 5,246 行**（含整个 `src/pages/Logs/`、`DataImport`/`DataImport_backup`、Permission*New 依赖簇、`ContractPermissionManagerNew` 838 行），另有 4,628 行的**第二套独立 SPA**（`src/partner/`，vite 多入口）与主应用货主端 6 个页面重复实现同一业务域。
7. **分层名义存在、实际失效**：`pages/` 60 文件 97,734 行占 `src` 的 **51%**，而 `hooks/` 仅 5,899 行（3.1%）、`lib/` 825 行（0.43%）——取数、业务规则、打印模板、权限判断仍大量写在页面组件里（`PaymentInvoice.tsx:308/:835`），`hooks/` 只覆盖了 `useFilterState` 等少数横切点，**没有形成"页面薄壳 + 领域层"的结构**。
8. **migration 不是函数定义的事实源**：7 个迁移文件用 `pg_get_functiondef()` 读出现网函数体、正则改写后 `EXECUTE` 回写（`20261127_13_function_permission_checks.sql:138→:167`、`202612121910_fix_project_functions_permission_guard.sql:7→:19`）。数据库真实定义无法从 git 重建，迁移不可在空库复现，且已产生 `_1114/_1120/_1128` 这类版本后缀函数并存。

**与历史背景核对（不照抄）**：① 复制粘贴注释仍成立；② 大文件行数成立（差 1 行为计数口径）；③ "合并成 1 个 ApprovalListPage 可降到 ~4,500 行"**方向成立但目标过于乐观**——两两已漂移，必须先做行为对齐测试再合并；按本次逐函数切分，6 页 15,385 行现实目标约 **8,000 行**（共享层 ~6,200 + 6 个壳 ~1,800），见 P0-1 切分清单；④ 历史提法"路由重复定义 / 两套入口并存"**部分不成立**：`App.tsx` 141 条 path **无重复**、`App.lazy.tsx` 不是第二入口而是被 `App.tsx:20-124` 引用的注册表；真正的"两套入口"是 `partner.html`→`src/partner/main.tsx` 的独立 SPA（见 P1-5）。

---

## 1. 缺陷清单

### P0（阻断可持续维护 / 直接导致业务行为分叉）

#### P0-1 六个财务页复制粘贴且已漂移，同一功能两处不同规则

- **证据（注释级）**：`src/pages/InvoiceAudit.tsx:2`、`src/pages/PaymentInvoice.tsx:2` —— 「描述: 开票审核页面 - 完全复制自PaymentAudit，将付款逻辑改为开票逻辑」。
- **证据（行级重合，排除空行后）**：
  - `PaymentAudit.tsx`(2518) ↔ `PaymentRequestsList.tsx`(2322)：相同非空行 **1651**，占较小文件 **78%**；最长连续相同块 = `PaymentAudit.tsx:2118-2333` 共 **216 行**（与 `PaymentRequestsList.tsx` 逐字节相同）。
  - `PaymentInvoice.tsx`(3047) ↔ `InvoiceAudit.tsx`(2469)：相同非空行 **1718**，占 **76%**。
  - `InvoiceAudit.tsx` ↔ `InvoiceRequestManagement.tsx`：相同非空行 **846**，占 **39%**。
  - 函数名 Jaccard：`PaymentAudit↔PaymentRequestsList 79.3%`、`InvoiceAudit↔PaymentInvoice 67.5%`、`InvoiceAudit↔InvoiceRequestManagement 55.6%`、`PaymentInvoice↔InvoiceRequestManagement 52.7%`（`scripts/sim.mjs`）。
  - **14 个同名 handler 在 6 个文件里各写一遍**：`handleSelectAllOnPage / handleFilterChange / getCurrentBatchValue / isAllOnPageSelected / handleRequestSelect / handlePageChange / handlePageSizeChange / handleBatchInputConfirm / handleViewDetails / handleViewWaybillDetail / clearFilters / openBatchInputDialog / closeBatchInputDialog / showDivider`（`cat *.funcs | sort | uniq -c` 计数=6）。
- **证据（已漂移，非简单冗余）**：
  - `generatePartnerTable`：`PaymentAudit.tsx:983` vs `PaymentRequestsList.tsx:772`，函数体 108 行结构相同但**运单排序逻辑已被改不同**——前者仅按运单号字典序，后者改为「先按 loading_date 降序、再按运单号升序」（diff 差异 38+ 行）。→ 同一"付款申请表"在两条入口打印出的行顺序不同。
  - `handleBatchApprove`：`PaymentAudit.tsx:584` vs `InvoiceAudit.tsx:467`，一处用 `request_id`、一处用 `request_number` 作为批量匹配键（diff 38 行）。→ 键名口径独立演化，任一侧修 bug 另一侧不会同步。
  - 打印/汇总生成函数各写 3 份：`generateInvoiceRequestFormHTML`（`InvoiceAudit.tsx:917`、`InvoiceRequestManagement.tsx:1010`、`PaymentInvoice.tsx:835`）、`generateDynamicSummary`（`:937 / :1014 / :854`）、`handleBatchApprove`（3 处）、`handleRollbackApproval`（4 处）、`handleBatchRollbackApproval`（3 处）。
- **影响**：任何一次财务规则调整（审批状态机、打印抬头、排序、权限判定）都要改 3–6 处且极易漏改；已出现的不一致会直接体现在**对客付款/开票 PDF**上；回归测试无法覆盖（6 个页面 0 单测）。
- **修复建议**（分两步，先对齐后合并）：
  1. 抽出 3 个无 UI 的 domain 模块：`services/approval/batchApprove.ts`（统一用 `request_id` 还是 `request_number` 由业务确认）、`services/approval/printFormBuilder.ts`（`generatePartnerTable`/`generateInvoiceRequestFormHTML`/`generateDynamicSummary` 单一实现）、`hooks/useApprovalList<T>`（筛选/分页/跨页全选/批量选择）。
  2. 以「打印排序」「批量审批键」两处差异为切入点，先写 4–6 个快照测试锁定期望行为，再让 6 个页面改调同一实现，最后合并为 `ApprovalListPage`。
- **公共层切分清单（按"搬什么、搬到哪、消掉多少"）**：

  | 目标模块 | 从 6 页搬出的内容（锚点） | 预计行数 | 页面侧保留 |
  |---|---|---|---|
  | `services/approval/approvalApi.ts` | 6 份 `fetchPaymentRequests`/`fetchInvoiceRequests`（`PaymentAudit.tsx:241`、`PaymentInvoice.tsx:308`、`PaymentRequest.tsx:292` 等）+ 状态流转 RPC 调用 | ~900 | 仅传筛选参数 |
  | `services/approval/batchApprove.ts` | `handleBatchApprove`×3（`PaymentAudit.tsx:584`、`InvoiceAudit.tsx:467`、`PaymentInvoice.tsx:523`）、`handleRollbackApproval`×4、`handleBatchRollbackApproval`×3 | ~1,100 | 只做按钮 loading/提示 |
  | `services/approval/printFormBuilder.ts` | `generatePartnerTable`×3（`PaymentAudit.tsx:983`、`PaymentRequestsList.tsx:772`…）、`generateInvoiceRequestFormHTML`×3、`generateDynamicSummary`×3 | ~1,700 | 只触发 `window.open` |
  | `hooks/useApprovalList.ts` | 14 个同名 handler（全选/翻页/页大小/筛选同步/批量输入弹窗） | ~700 | 一行 hook 调用 |
  | `components/approval/ApprovalTable.tsx` | 6 份表格 JSX（含列定义、状态徽章、批量操作条） | ~1,500 | 传 `columns`/`data`/`actions` |
  | `hooks/useApprovalPermission.ts` | 6 页各自的按钮级权限判断（`hasPermission('payment.approve')` 等散落判断） | ~300 | `<Can permission=...>` |
  | **合计抽出** | | **~6,200** | 6 个壳页各 ~250–400 行 |

  目标结构：`routes/approval/{payment,invoice}` 各一个 30 行配置文件（列、按钮、打印模板 key），由同一个 `ApprovalListPage` 渲染；**6 页 15,385 行 → 共享层 ~6,200 + 6 壳 ~1,800 ≈ 8,000 行**（比"降到 4,500 行"更保守，因为行为对齐测试与 6 套差异化列定义必须保留）。
- **工作量估算**：15,385 行 → 目标约 8,000 行（共享层 + 6 个壳），**15–20 人日**（含行为对齐测试与灰度回归）。

#### P0-2 `relaxedSupabase = supabase as any` 系统性关闭数据库类型检查

- **证据**：`src/lib/supabase-helpers.ts:7` `export const relaxedSupabase = supabase as any;`；同文件 `:10-46` 的 `insertRecord/updateRecord/selectRecords` 全部 `<T = any>` + `error: any`。
- **证据（覆盖面）**：引用 `relaxedSupabase` 的文件 **185 个**；以 `import { relaxedSupabase as supabase }` 别名导入的 **175 个**（如 `PaymentAudit.tsx:11`、`PaymentInvoice.tsx:7`、`VehicleTracking.tsx:9`）；仍使用类型化 client 的仅 **33 处**。比例约 **5.3 : 1**。
- **影响**：`src/integrations/supabase/types.ts`（8634 行生成物）对 1/3 代码完全失效；数据库字段重命名、migration 删除列、RPC 参数变更**不会再被编译器发现**（只有线上 500）。这正是 baseline 中「`tsc` 0 错误但 eslint 582 error」的结构性原因——错误被 `any` 提前吞掉。
- **修复建议**：给 `relaxedSupabase` 加 `@deprecated` 注释并把「新增引用」纳入 eslint `no-restricted-imports` 黑名单（只减不增）；按 `services/` → `hooks/` → `pages/` 顺序逐批替换为类型化 client；`paymentInvoiceApi.ts`（`any` 计数=0）已证明团队有能力写出强类型数据层，可作为模板。
- **工作量估算**：**8–12 人日**（纯机械替换 + 每批跑 `tsc`），收益是让后续所有 P1 的排查成本显著下降。

---

### P1（显著拖慢迭代 / 拉高故障率）

#### P1-1 三个巨石组件职责混杂，边界不清

| 文件 | 行数 | 职责数 | 具体职责锚点（file:line） | 应拆边界 |
|---|---|---|---|---|
| `VehicleTracking.tsx` | 3332 | ~8 | 车辆查询 `:669 handleSearch`；单车同步 `:760`；批量同步 `:222/:912`；新增并同步 `:1071`；批量新增同步 `:1822`；定位 `:1120/:1562`；Token 刷新 `:2116/:2170`（`supabase.functions.invoke('get-tracking-token')`）；地图/弹窗渲染（55 处 Dialog） | 查询、同步编排、Token、Map 视图拆为 4 个子组件/页面级容器；逻辑留在 `useVehicleTracking`/`useVehicleSync`（已存在但组件仍超 3 千行） |
| `PaymentInvoice.tsx` | 3047 | ~9 | 列表取数 `:308 fetchInvoiceRequests`（`useEffect` `:408`）；选项加载 `:414`；批量审批/回滚 `:523/:579/:605`；打印表单 HTML 生成 `:835`；收款/退款/对账 `:1231/:1350/:1418`；详情/运单详情 `:1482/:1648`；删除 `:1703`；JSX 内联取数 `:2345` | 审批动作、收款动作、打印生成、详情弹窗、列表容器 5 个模块；主页面只保留布局与筛选 |
| `PaymentRequest.tsx` | 2686 | ~10 | 筛选态 `:215 useFilterState`；取数 `:292/:315`；格式化 `:358-:508`；排序 `:363`；跨页选择 `:548/:549`；申请付款（V2 RPC）`:564/:617`；批量改成本 `:1214`；批量改链路 `:1337`；可编辑判定 `:478` | 表格列定义/格式化器外置、批量改价独立组件、申请付款流程独立 hook；渲染 JSX 段 `:1546-2686` 约 1140 行应拆子组件 |

- **量化**：三文件渲染 JSX 段分别占全文件 **32% / 42% / 42%**（`VehicleTracking.tsx:2263`、`PaymentInvoice.tsx:1781`、`PaymentRequest.tsx:1546` 至文件尾）。
- **影响**：任一改动需通读 2–3 千行；IDE 卡顿、review 覆盖不全；已实际导致上述 P0-1 漂移。
- **建议**：按上表边界抽子组件与 hook；目标单文件 ≤ 600 行。
- **估算**：每文件 3–5 人日，合计 **10–14 人日**。

#### P1-2 懒加载"双注册表"，新增页面易漏注册/重复注册

- **证据**：`src/App.lazy.tsx` 导出 **95** 个 `conditionalLazy(...)`；同时 `src/App.tsx:132-161` 另写 **25** 个 `lazy(() => import(...))`（注释原文「需要单独懒加载的组件（App.lazy.tsx 中没有）」），合计 120 个懒加载组件分两处维护。实例：`PaymentAudit`/`InvoiceAudit`/`InvoiceRequestManagement` 只出现在 `App.tsx:136,150,151`，不在 `App.lazy.tsx`；其余财务页在 `App.lazy.tsx`。
- **正面结论**：路由 **141 条 path 无重复**（`grep -oE 'path="' | sort | uniq -d` 为空）；142 个 `<Route>` 全部被**同一个** `<Suspense>`（`App.tsx` 尾部）包裹，懒加载**覆盖完整**。
- **影响**：双注册表无收敛点；新人加页面常漏注册进 `App.lazy.tsx` 而内联到 `App.tsx`，导致 `App.tsx` 继续膨胀（现 1031 行）。
- **建议**：统一收敛到 `routes.ts`/`App.lazy.tsx` 单一注册表 + 表驱动 `Routes` 渲染，删除 `App.tsx:132-161` 内联段。
- **估算**：**1–2 人日**。

#### P1-3 数据获取以手写 `useEffect` 为主，无缓存、无竞态保护、存在重复请求

- **证据（模式占比）**：`@tanstack/react-query` 文件 **22**；含 `useEffect` 的文件 **221**；`useEffect` 且直接 `supabase.from` 的 **15**；全仓库 `.from(` **847** 处、`.select(` **496** 处；`services/` 仅 20 个顶层文件（+11 子目录），绝大多数页面仍直连 supabase。
- **证据（无竞态保护）**：`AbortController` 仅 **5** 个文件、`let cancelled/isMounted` 仅 **1** 个文件。
- **证据（重复请求典型）**：`PaymentAudit.tsx` 中 `fetchPaymentRequests()` 被调用 **13 处**（`:419,474,575,628,660,729,1438,1791,1968,1995,2022,2055`），每个写操作后手动全量重取；`PaymentRequestsList.tsx` 同类调用 14 处。`PaymentInvoice.tsx:408-411` 取数 `useEffect` 以 `eslint-disable react-hooks/exhaustive-deps` 压制依赖，筛选变化时无取消 → 快速切筛选存在**后发先至覆盖**风险。
- **影响**：无跨组件缓存（同一表被多页各取一次）、竞态导致列表/统计错乱、切窗口重复打接口。
- **建议**：先统一 `payment-invoice`/`approval` 域的 query key 与 `useQuery` 封装（mobile 端已有成熟用法可参考：`MobileHome.tsx:146`、`MobileProjectDashboard.tsx:162`），写操作后 `invalidateQueries` 取代 13 处手动 `fetch*`。
- **估算**：**6–8 人日**（仅覆盖财务/审批 6 个高价值页面）。

#### P1-4 `QueryClient` 无 `defaultOptions`，全局 `staleTime=0` + 窗口聚焦重取

- **证据**：`src/App.tsx:163` `const queryClient = new QueryClient();`（全仓库唯一实例）——未设 `defaultOptions.queries.staleTime / refetchOnWindowFocus / retry`。仅有部分页面在各自 `useQuery` 里单独写 `staleTime`（如 `MobileHome.tsx:146`、`MobileHomeNew.tsx:406`）。
- **影响**：22 个 query 文件里未单独设置者，**每次窗口聚焦都重新请求**；默认 `retry:3` 在接口故障时会放大 3 倍请求量。
- **建议**：在 `App.tsx:163` 设 `defaultOptions:{queries:{staleTime:60_000, refetchOnWindowFocus:false, retry:1}}`，个别页面再按需覆盖。
- **估算**：**0.5 人日**，风险极低。

#### P1-5 第二套独立 SPA（`src/partner/`）与主应用货主端重复实现同一业务域

- **证据**：`vite.config.ts:162-165` `rollupOptions.input` 额外挂 `partner: partner.html`；`partner.html:39` 加载 `/src/partner/main.tsx`；`src/partner/` 共 **15 文件 / 4,628 行**，自带 `BrowserRouter`/`HashRouter`（`src/partner/App.tsx:148,155`）与独立 `api`、`client`、`theme`（`../api`、`../client`、`../theme`）。
- **重复证据**：`src/partner/pages/` 6 页（Dashboard/Profile/Reconcile/Statement/StatementDetail/Waybills）与主应用 `src/pages/mobile/shipper/` 6 页（Home/PendingPayments/Recharge/Settings/Transactions/Waybills）服务同一"货主/合作方"域，两套 UI + 两套取数，无共享组件（partner 仅复用 `@/components/ui/*` 与 `@/lib/utils`）。
- **影响**：货主侧任何一次改动都要做两遍；两套认证/权限口径不同易分叉；构建产物体积叠加。
- **建议**：确认 `/partner` 是否仍在线；若在用，评估并入主应用 `/m/shipper/*` 或反过来统一；若已弃用，整体下线（见 P2-4）。
- **`[未验证]`**：`/partner` 入口当前是否在线上有真实流量（需访问日志/CF Analytics 确认）。

#### P1-6 确认死代码 5,246 行 + `New/backup` 依赖簇

- **证据（外部零引用，已逐一 grep 确认）**：
  - 整个 `src/pages/Logs/`：`AuditLogs.tsx`(507)、`index.tsx`(231)、`WaybillLogs.tsx`(722) —— `pages/Logs` 无任何 import；实际用的是 `pages/Settings/AuditLogs`（`App.tsx:65,509`）。
  - `src/pages/DataImport.tsx`(556)、`src/pages/DataImport_backup.tsx`(381) —— 0 引用。
  - `src/pages/TestPDFGeneration.tsx`(86)、`src/pages/mobile/MobileOptimizationDemo.tsx`(411)、`src/pages/mobile/MobileProjects.tsx`(386)、`src/pages/EnhancedPermissionManagement.tsx`(30)、`src/pages/UserManagementNew.tsx`(12) —— 0 引用。
  - `src/pages/PermissionManagementNew.tsx`(12) → `components/permissions/UnifiedPermissionManagerNew.tsx`(176) → `UserPermissionManagementNew.tsx`(358) + `RoleManagementNew.tsx`(274)：入口 `PermissionManagementNew` 无人引用 → **整簇死代码**。
  - `src/components/contracts/ContractPermissionManagerNew.tsx`(838) —— 0 引用（在用的是 `ContractPermissionManager` 与 `...Enhanced`）。
  - `src/examples/PartnerProjectExample.tsx`(1 文件)、`src/sql/create_tables.sql` —— 0 引用。
- **合计**：上列 `src/` 内确认死代码 **5,246 行**。
- **影响**：搜索/重构噪声、误导新人（`*New`/`*backup` 无法判断哪个在用）、lint 与构建时间浪费。
- **建议**：按清单逐个删除（每个先 `git grep` 二次确认），`EnhancedLocations`/`EnhancedWaybillMaintenance` 等"Enhanced 仍在用"的**保留**，不要一刀切。
- **估算**：**0.5 人日**。

#### P1-7 分层与模块边界：`pages` 承担了本该在 `hooks`/`lib`/`services` 的职责

- **证据（规模分布，本机实测）**：

  | 目录 | 文件数 | 行数 | 占 src 行数 |
  |---|---|---|---|
  | `src/pages` | 60 | 97,734 | **51.3%** |
  | `src/components` | 91 | 55,493 | 29.1% |
  | `src/services` | 21 | 7,237 | 3.8% |
  | `src/utils` | 31 | 6,124 | 3.2% |
  | `src/hooks` | 35 | 5,899 | **3.1%** |
  | `src/lib` | 10 | 825 | **0.43%** |
  | `src/contexts` | 1 | 559 | 0.29% |

- **证据（职责错位，逐条可验证）**：
  - 数据访问写在页面：`src/pages/PaymentInvoice.tsx:308 fetchInvoiceRequests`、`src/pages/PaymentAudit.tsx:241 fetchPaymentRequests`；`pages/` 下 **117 个文件**出现 `supabase` 引用，其中 **91 个**直接引用 `relaxedSupabase`——页面即数据层。
  - 业务规则写在页面：`PaymentInvoice.tsx:1231/:1350/:1418`（收款/退款/对账计算）、`PaymentRequest.tsx:564/:617`（V2 RPC 申请付款编排）。
  - 渲染模板/导出写在页面：`PaymentInvoice.tsx:835 generateInvoiceRequestFormHTML`（拼 HTML 字符串）、`PaymentAudit.tsx:983 generatePartnerTable`。
  - `lib/` 只剩工具函数与 `supabase-helpers.ts`，且后者 `:7` 的核心内容是 `supabase as any`（反向封装）；`contexts/` 只有 `AuthContext.tsx` 一个 559 行文件，权限/租户/字典等本可共享的横切状态没有 context。
  - 正面样板（说明团队有能力分层，只是没推广）：`src/hooks/useFilterState.ts` 被 `PaymentRequest.tsx:215` 复用；`src/services/paymentInvoiceApi.ts` 的 `any` 计数为 0。
- **影响**：页面无法单元测试（60 个页面 0 测例集中在组件层）；同一取数逻辑在 6 个财务页各写一遍（P0-1）；`hooks/` 空转导致新增页面只能继续复制。
- **修复建议（切分顺序，不要一次性大重构）**：
  1. 先立规矩：`pages/**` 禁止 import `supabase`/`relaxedSupabase`，数据访问只能经 `services/*` 或 `hooks/use*Query`，用 eslint `no-restricted-imports` 卡住新增（存量加 overrides 白名单，只减不增）。
  2. 按业务域补 3 个领域层：`services/approval/`（审批/批量/回滚）、`services/print/`（3 套打印模板合一）、`services/payment/`（收款/退款/对账口径）。
  3. `hooks/` 补齐 `useApprovalList`、`usePagination`、`useBatchSelection`、`usePermissionGate` 四个横切 hook，把 14 个重复 handler 收口。
- **估算**：**10–14 人日**（含第 1 步 lint 规则 0.5 人日，可与 P0-1 合并实施）。

#### P1-8 migration 非事实源：函数体靠 `pg_get_functiondef` + `EXECUTE` 运行时改写

- **证据（7 个迁移文件，`grep -rl pg_get_functiondef supabase/migrations/*.sql`）**：
  - `supabase/migrations/20261127_13_function_permission_checks.sql:138` `SELECT pg_get_functiondef(p.oid) INTO v_def` → `:167 EXECUTE v_new;`（读出函数体、字符串替换后回写，`:199→:221` 同型第二处）
  - `supabase/migrations/20261127_14_remaining_function_checks.sql:124→:148`
  - `supabase/migrations/20261127_15_readonly_function_checks.sql:105→:130`
  - `supabase/migrations/202612121910_fix_project_functions_permission_guard.sql:7→:19`、`:22→:34`（`EXECUTE d`）
  - `supabase/migrations/20251114_complete_rebuild_function.sql:14`、`supabase/migrations/20261127_12_function_audit_cleanup.sql:156`、`supabase/migrations/导出运单管理函数_完整版.sql:18/:34`（读取/导出用途）
  - 另有 `supabase/migrations/backup/20251110_backup_current_function_from_db.sql:16/:28` 也读取函数体（备份用途，不计入 7）。
- **影响**：
  1. **git 里没有函数的权威定义**——最终函数体 = 迁移执行时的数据库状态 + 正则替换结果，换一台空库按序重放**得不到同样结果**（`EXECUTE` 时 `pg_proc` 里可能还没有该函数，或已有被手工改过的版本）。
  2. 迁移不可 review：diff 里只有「把 X 替换成 Y」，看不到改完后的完整函数，评审无法判断语义。
  3. 权限补丁只能不断叠加，已产生 `get_invoice_requests_filtered_1114`、`batch_recalculate_partner_costs_1120`、`update_logistics_record_via_recalc_1128` 等**带日期后缀的同名变体并存**（见 `20261127_13_function_permission_checks.sql:130-135` 的待处理函数清单），调用方需知道调哪个版本。
  4. 与 P0-2 叠加：前端 `any` 已不校验 RPC 签名，后端函数体又不可追溯，**"数据库改了但没人知道"** 是当前最高概率的线上事故形态。
- **修复建议**：`pg_dump --schema-only` 或逐函数 `pg_get_functiondef` 导出**当前全部函数**作为新基线 migration（一次性 1 人日）；此后任何函数变更必须提交完整 `CREATE OR REPLACE FUNCTION`；禁止 `EXECUTE` 改体，用 `supabase db diff -f <name>` 生成迁移；清理 `_1114/_1120/_1128` 变体（保调用方最多的一个，其余 `DROP`）。
- **估算**：**2–3 人日**（导出基线 1 + 变体收敛 1 + 流程约束 0.5）。

---

### P2（技术债 / 一致性）

#### P2-1 `eslint-disable` 38 处，其中 31 处压制 `react-hooks/exhaustive-deps`
- **证据**：`@ts-ignore` **0**、`@ts-expect-error` **0**（正面结论：无全局类型逃逸指令）；`eslint-disable` **38**：`exhaustive-deps` 34（next-line 31 + disable-line 3）、`no-explicit-any` 3、`react-refresh/only-export-components` 1。
- **集中点**：`src/pages/mobile/internal/MobileQuickEntry.tsx:812,820,831,839,847,857`（6 处）、`src/pages/Home.tsx:167,177,184`、`src/pages/InvoiceRequestManagement.tsx:1577,1612`、`src/pages/PaymentInvoice.tsx:410`。
- **影响**：依赖数组被人工跳过 = 闭包陈旧值（stale closure）风险，且掩盖了 P1-3 的重复请求。
- **建议**：逐处改为 `useCallback` + 正确依赖，或将取数迁到 `useQuery` 后自然消除。

#### P2-2 `any` 分布 top10（排除生成物 `types.ts`）
- 精确模式（`: any` / `as any` / `<any>` / `any[]` / `Promise<any>` / `Record<..,any>`，排除 `types.ts`）共 **519** 处；宽松计 **557**；baseline 用 eslint `no-explicit-any` 计 **570**，三者口径不同、结论一致：**约 5 百处**。

| 文件 | 处数 | 代表行 |
|---|---|---|
| `src/pages/PartnerHierarchyManagement.tsx` | 36 | `:18 ({ node, level, ... }: any)`、`:140 const roots: any[]`、`:143 forEach((item: any)` |
| `src/pages/BusinessEntry/hooks/useExcelImportWithUpdate.ts` | 21 | `:66-68 Array<{ record: any }>` |
| `src/components/permissions/UserManagement.tsx` | 17 | — |
| `src/pages/internal/FleetManagerConfig.tsx` | 15 | — |
| `src/components/contracts/ContractPermissionManager.tsx` | 15 | — |
| `src/utils/enhancedValidationUtils.ts` | 14 | — |
| `src/utils/enhancedLoggingUtils.ts` | 13 | — |
| `src/pages/BusinessEntry/components/ReactSelectCreatable.tsx` | 11 | — |
| `src/utils/resourceLoader.ts` | 10 | — |
| `src/pages/mobile/MobileHome.tsx` | 10 | — |

- **判断**：`any` 集中在**权限/层级树/导入**（结构复杂的 UI 数据）与 `utils`，不在核心财务计算（`paymentInvoiceApi.ts` 的 `any` 计数=0，`money.ts` 强类型）。→ **真实水位：数据层尚可，UI 层与工具层较差**；叠加 P0-2 的 `relaxedSupabase` 后，整体类型安全约「半开」。
- **根因归类（按模式 grep 计数，存在重叠，不可简单相加）**：

  | 根因类别 | 计数 | 代表证据 | 可修复性 |
  |---|---|---|---|
  | 数据库行 / RPC 结果被 `as any` 抹平（`relaxedSupabase` 传导） | **223** 处引用点 | `src/lib/supabase-helpers.ts:7`；`PaymentAudit.tsx:11` | 高——补 `Database['public']['Tables'][...]['Row']` 泛型即可，机械替换 |
  | 函数参数 / 返回值显式 `: any`、`Promise<any>` | **366** | `PartnerHierarchyManagement.tsx:18`（树节点 props） | 中——多数可用接口定义 |
  | `catch (e: any)` / `error: any` | **127** | 各页面 catch 块 | 高——统一 `unknown` + `instanceof Error` |
  | 集合 `any[]` / `Array<any>` | **83** | `PartnerHierarchyManagement.tsx:140 const roots: any[]` | 中 |
  | `Record<string, any>`（配置 / JSON 字段 / 动态表单） | **30** | `FleetManagerConfig.tsx` 等 | 中 |
  | 第三方组件回调（ReactSelect、树、Excel 导入库） | 与上重叠 | `ReactSelectCreatable.tsx`(11)、`useExcelImportWithUpdate.ts:66` | 低优先——包一层适配器 |

  结论：**约 40%（223/554）的 `any` 是同一个源头（P0-2）的传导**，修掉 `relaxedSupabase` 可一次性消除最大一块；`catch` 类 127 处可脚本化批量改；真正需要设计的是权限树与动态表单，占少数。

#### P2-3 未注册页面
- 已列 P1-6 的确认死页面；另确认 `src/pages/ContractDetail.tsx` **全仓库零引用**（`App.tsx`/`App.lazy.tsx` 无 import，仅存在同名但不同的 `components/mobile/MobileContractDetail.tsx`）→ 死页面，可删。
- **已核实非死页面（修正初稿的疑问）**：`PartnerHierarchyManagement` 在 `App.tsx:135` 懒加载、`:269` 路由 `/partners/hierarchy`、`:639` 移动端布局三处使用，是在用页面。

#### P2-4 仓库垃圾入库（与安全/卫生交叉，建议交 sec-auditor 汇总）
- `__pycache__/36.cpython-313.pyc` **已入库**（`git ls-files` 命中），而 `.gitignore` 未忽略 `__pycache__`（仅含 `supabase/.temp/`）。
- `temp/` 18 文件 2,589 行已入库（`_check_*.py`、`_line*_old.txt` 等一次性脚本/中间产物）。
- `invoice-features-backup/` 14 文件 6,916 行已入库，且**含整份旧 `src/App.tsx`、旧 `src/config/permissions.ts`、旧迁移 SQL**——存在被误当"现网代码"引用/重复执行 migration 的风险。
- 根目录 4 个临时 HTML 已入库：`cost_report.html`(105KB)、`多维物流成本核算0.99版.html`(104KB)、`网络货运成本点位.html`(35KB)、`partner.html`(2.3KB，后者是 P1-5 的正式入口，勿删)。
- `36.py`(1,837 行)、`gen_advanced_log.py`、`find_duplicate_functions.sql`、`function_version_check_report.md` 等散落在仓库根。
- **建议**：`.gitignore` 增 `__pycache__/`、`temp/`、`invoice-features-backup/`；`git rm -r --cached` 后归档到仓库外；根目录临时 html/md 移入 `docs/archive/`。

---

## 2. 量化数据表

### 2.1 规模基线（本机实测）

| 项 | 数字 | 命令 |
|---|---|---|
| `src` 下 .ts/.tsx 文件 | 514 | `find src -name '*.ts*'` |
| `src` 总行数（`wc -l` 求和） | 190,465 | 逐文件 `wc -l` 累加（baseline 190,979 为另一口径，差异来自计数工具，非改码） |
| 最大文件 `types.ts`（生成物） | 8,634 | — |
| `supabase/migrations/*.sql` | 293 文件 / 69,113 行 | `ls|wc -l`、`wc -l` 求和 |

### 2.2 Top 6 财务页相似度（核心证据）

| 文件对 | 完全相同非空行 | 占较小文件 | 含空行相同行 | 函数名 Jaccard |
|---|---|---|---|---|
| PaymentAudit ↔ PaymentRequestsList | 1651 | **78%** | 1822 (78%) | **79.3%** |
| PaymentInvoice ↔ InvoiceAudit | 1718 | **76%** | 1890 (77%) | **67.5%** |
| InvoiceAudit ↔ InvoiceRequestManagement | 846 | 39% | 961 (41%) | 55.6% |
| PaymentInvoice ↔ InvoiceRequestManagement | — | — | 964 (41%) | 52.7% |
| PaymentAudit ↔ InvoiceAudit | — | — | 1204 (49%) | 26% |

- 最长逐字节相同块：**216 行**，`PaymentAudit.tsx:2118-2333` ≡ `PaymentRequestsList.tsx`。
- 6 文件行数合计 **15,385** 行（`wc -l`；按编辑器行号 15,391，差 1 行/文件为末尾无换行，属口径差异）；**14 个同名 handler 各写 6 份**，30+ 个各写 4–5 份。

### 2.3 巨石文件职责

| 文件 | 行数 | 职责数 | useState | useEffect | Dialog 引用 | 主 JSX 起点 | JSX 占比 |
|---|---|---|---|---|---|---|---|
| VehicleTracking.tsx | 3332 | ~8 | 34 | 0（取数在 hook） | 55 | 2263 | 32% |
| PaymentInvoice.tsx | 3047 | ~9 | 51 | 4 | 113 | 1781 | 42% |
| PaymentRequest.tsx | 2686 | ~10 | 37 | 4 | 93 | 1546 | 42% |

### 2.4 类型安全 / lint 抑制

| 指标 | 数字 |
|---|---|
| `@ts-ignore` / `@ts-expect-error` | 0 / 0 |
| `eslint-disable` 合计 | 38（exhaustive-deps 34、no-explicit-any 3、react-refresh 1） |
| `any` 显式用法（排除 types.ts） | 519（精确）/ 557（宽）/ 570（eslint 口径） |
| `unknown` 显式用法（排除 types.ts，良好实践对照） | 406 |
| **`relaxedSupabase`（`as any`）引用文件** | **185（其中 175 以 `as supabase` 别名）** |
| 类型化 supabase client 引用 | 33 |

### 2.5 数据获取模式

| 指标 | 数字 |
|---|---|
| `@tanstack/react-query` 文件 | 22 |
| 含 `useEffect` 文件 | 221 |
| `useEffect` + 直连 `supabase.from` 文件 | 15 |
| `.from(` 调用处 / `.select(` | 847 / 496 |
| `AbortController` 文件 / 取消标志文件 | 5 / 1 |
| `PaymentAudit` 手动 `fetchPaymentRequests()` 调用点 | 13 |
| `QueryClient` 默认配置 | 无（`App.tsx:163`，staleTime=0） |

### 2.6 路由与代码分割

| 指标 | 数字 |
|---|---|
| `App.tsx` `<Route>` / 唯一 `path` / 重复 path | 142 / 141 / **0** |
| `<Suspense>` 包裹数 | 1（覆盖全部路由） |
| `App.lazy.tsx` 懒组件导出 | 95 |
| `App.tsx:132-161` 内联懒组件 | 25 |
| 第二 SPA `src/partner` | 15 文件 / 4,628 行（`vite.config.ts:162-165` 多入口） |

### 2.7 死代码

| 类别 | 规模 |
|---|---|
| `src/` 内确认死代码（外部 0 引用） | **5,246 行** |
| `invoice-features-backup/` | 14 文件 / 6,916 行（含旧 App.tsx / 旧权限配置 / 旧 migration） |
| `temp/` 一次性脚本 | 18 文件 / 2,589 行 |
| 根目录临时 html | `cost_report.html` 105KB、`多维物流成本核算0.99版.html` 104KB、`网络货运成本点位.html` 35KB |
| 已入库 `__pycache__` | `36.cpython-313.pyc` 1 个 |

---

## 3. 重构优先级与工作量估算

| 优先级 | 事项 | 依赖 | 估算（人日） | 收益 |
|---|---|---|---|---|
| 1 | **P0-1** 抽 `printFormBuilder`/`batchApproveService`/`useApprovalList`，先对齐"打印排序/批量审批键"两处漂移，再合并 6 页 | 需 4–6 个快照测试兜底 | 15–20 | 15,385 → ~8,000 行；消除财务出表不一致 |
| 2 | **P0-2** `relaxedSupabase` 退出（services→hooks→pages 分批，`no-restricted-imports` 只减不增） | 可并行 | 8–12 | 让 `tsc` 恢复真实约束，降低后续所有排查成本 |
| 3 | **P1-6 + P2-4** 删死代码、清理入库垃圾 | 无 | 1 | 立即减少 5,246 行噪声，去掉误引用风险 |
| 4 | **P1-4** `QueryClient` 默认配置 | 无 | 0.5 | 立刻减少窗口聚焦重复请求 |
| 5 | **P1-2** 懒加载单一注册表（表驱动 Routes） | 与 1 有交叠可合并做 | 1–2 | `App.tsx` 收敛，防漏注册 |
| 6 | **P1-3** 财务/审批域迁 `useQuery` + `invalidateQueries` 取代 13 处手动重取 | 依赖 2 的类型化 client | 6–8 | 去重复请求、去竞态 |
| 7 | **P1-1** 3 个巨石组件拆子组件/hook | 与 1、6 有交叠 | 10–14 | 单文件 ≤600 行 |
| 8 | **P1-5** 处置 `src/partner` 第二 SPA（确认在用则合并，不用则下线） | 需产品/运维确认流量 `[未验证]` | 3–8 | 去货主域双实现 |
| 9 | **P1-7** 分层收口：`pages` 禁 import supabase + 补 3 个 domain service + 4 个横切 hook | 与 1 合并实施，先立 lint 规则 | 10–14 | 页面变薄壳，新增页不再复制 |
| 10 | **P1-8** 函数定义基线化：`pg_get_functiondef` 导出全量基线，禁 `EXECUTE` 改体，收敛 `_1114/_1120/_1128` 变体 | 需 DB 只读权限 | 2–3 | 迁移可在空库复现，函数变更可 review |
| 11 | **P2-1/P2-2** 清理 `eslint-disable`、收敛 `any` top10（先批量改 127 处 `catch (e:any)`） | 依赖 2 | 3–5 | lint 从 582 error 下降 |

**总量级**：约 **60–87 人日**；建议按 1→2→3→4 先做"低风险高收益"四步（约 25–34 人日）解决 80% 的可维护性问题，其中第 3、4 步合计 1.5 人日可立即执行；P1-8 的"导出函数基线"（1 人日）建议本周内先做，避免数据库现状继续漂移。

---

## 4. 对历史审计结论的核对

| 历史说法 | 本次核实 | 依据 |
|---|---|---|
| 6 个财务页是复制粘贴，源码有「完全复制自 PaymentAudit」注释 | **成立** | `InvoiceAudit.tsx:2`、`PaymentInvoice.tsx:2` |
| 大文件行数（VehicleTracking 3333 等） | **成立**（差 1 行为 `wc` 口径） | 见 2.3 |
| 合并成 1 个 ApprovalListPage 可 15,700→4,500 | **方向成立，工作量被低估** | 已漂移（`generatePartnerTable` 排序不同、`handleBatchApprove` 键不同），必须先对齐再合并 |
| 路由重复定义 | **不成立** | `App.tsx` 141 条 path 无重复 |
| 两套入口并存（App.tsx vs App.lazy.tsx） | **表述需修正**：App.lazy.tsx 是被引用的注册表，非第二入口；真正第二入口是 `partner.html`→`src/partner/main.tsx` | `App.tsx:20-124`、`vite.config.ts:162-165` |
| `src/examples`、`src/sql`、`invoice-features-backup` 未被引用 | **成立** | 逐一 grep 0 命中 |
| `__pycache__`/`temp` 是否入库 | **成立（已入库）** | `git ls-files` 命中 `__pycache__/36.cpython-313.pyc`、`temp/*` |

---

## 5. 复现命令

```bash
cd /e/shipment-data-view

# 规模
find src -type f \( -name '*.ts' -o -name '*.tsx' \) | wc -l                 # 514
find src -type f \( -name '*.ts' -o -name '*.tsx' \) -print0 | xargs -0 wc -l | tail -1

# 复制粘贴注释 / 漂移函数
grep -rn "完全复制自\|复制自" src/pages/*.tsx
git diff --no-index --numstat src/pages/PaymentAudit.tsx src/pages/PaymentRequestsList.tsx
diff -U 100000 src/pages/PaymentAudit.tsx src/pages/PaymentRequestsList.tsx   # 定位 216 行相同块
diff <(sed -n '983,1090p' src/pages/PaymentAudit.tsx) <(sed -n '772,879p' src/pages/PaymentRequestsList.tsx)

# 类型逃逸
grep -rn "relaxedSupabase as supabase" src --include=*.ts --include=*.tsx | wc -l   # 175
grep -rl "relaxedSupabase" src --include=*.ts --include=*.tsx | wc -l               # 185
grep -rnoE "(: any\b|as any\b|<any>|any\[\]|Promise<any>)" src --include=*.ts --include=*.tsx \
  | grep -v 'integrations/supabase/types.ts' | wc -l                                # 519

# 数据获取
grep -rl "@tanstack/react-query" src --include=*.ts --include=*.tsx | wc -l         # 22
grep -rl "useEffect" src --include=*.tsx --include=*.ts | wc -l                     # 221
grep -rn "fetchPaymentRequests()" src/pages/PaymentAudit.tsx | wc -l                # 13
grep -rn "new QueryClient" src/App.tsx                                              # :163

# 路由 / 懒加载
grep -oE 'path="[^"]+"' src/App.tsx | sort | uniq -d | wc -l                        # 0
grep -c "conditionalLazy" src/App.lazy.tsx                                          # 95
sed -n '132,161p' src/App.tsx                                                       # 25 inline lazy

# 死代码
for f in src/pages/Logs/*.tsx src/pages/DataImport*.tsx src/components/permissions/*New.tsx; do
  b=$(basename "$f" .tsx); grep -rq "$b" src --include=*.tsx --include=*.ts | grep -v "$f" || echo "DEAD $f"; done
git ls-files | grep -E 'pycache|^temp/|invoice-features-backup' 

# 相似度脚本（baseline 已提供）
node docs/audit-2026-12-14/scripts/sim.mjs

# 分层规模（P1-7）
for d in pages components hooks contexts lib services utils types; do
  n=$(ls src/$d 2>/dev/null | wc -l)
  l=$(find src/$d -type f \( -name "*.ts" -o -name "*.tsx" \) | while read f; do wc -l < "$f"; done | awk '{s+=$1} END{print s+0}')
  echo "$d file=$n lines=$l"; done
grep -rl "relaxedSupabase" src/pages --include=*.tsx | wc -l                          # 91

# any 根因归类（P2-2，模式间有重叠）
grep -rn "as any" src --include=*.ts --include=*.tsx | wc -l                          # 106
grep -rn ": any" src --include=*.ts --include=*.tsx | wc -l                           # 366
grep -rnE "catch *\(.*: *any" src --include=*.ts --include=*.tsx | wc -l              # 127
grep -rn "any\[\]" src --include=*.ts --include=*.tsx | wc -l                         # 83
grep -rn "Record<string, *any" src --include=*.ts --include=*.tsx | wc -l             # 30

# migration 非事实源（P1-8）
grep -rl "pg_get_functiondef" supabase/migrations/*.sql | wc -l                       # 7
grep -n "pg_get_functiondef\|EXECUTE" supabase/migrations/20261127_13_function_permission_checks.sql
grep -n "pg_get_functiondef\|EXECUTE d" supabase/migrations/202612121910_fix_project_functions_permission_guard.sql
```
