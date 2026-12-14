# 客观基线（主审实测，2026-12-14 11:45–12:05）

> 所有数字来自本机真实命令输出，命令附在每节末尾，可复现。
> 仓库 HEAD：`0bc0f3f5`（2026-12-14 06:29），分支 main，工作区干净。

## 1. 规模

| 项 | 数字 |
|---|---|
| 前端文件（src/*.ts,tsx） | 514 |
| 前端代码行 | 190,979 |
| SQL migration 文件 | 295（69,698 行） |
| Edge Functions | 目录 30 / 有代码 27（`delete-user-v2`、`sync-vehicle-id` 为空目录） |
| 页面（src/pages） | 60 |
| 单测文件 | 9 |
| →2000 行文件 | 9 个 |
| 1000–2000 行 | 25 个 |
| 500–1000 行 | 77 个 |

最大文件：`src/integrations/supabase/types.ts` 8635（生成物）、`VehicleTracking.tsx` 3333、`PaymentInvoice.tsx` 3048、`PaymentRequest.tsx` 2687、`PaymentAudit.tsx` 2519、`InvoiceAudit.tsx` 2470、`InvoiceRequestManagement.tsx` 2344、`PaymentRequestsList.tsx` 2323。

## 2. 质量门禁实测

| 检查 | 结果 | 是否进门禁 |
|---|---|---|
| `tsc --noEmit -p tsconfig.app.json` | **0 错误**（exit 0） | 是 |
| `vitest run` | **164 tests / 9 files 全通过**，4.5s | 是 |
| `eslint src` | **582 error + 135 warn，187/514 文件有问题** | **否**（`npm run build` 不含 lint） |
| 覆盖率 | 9 个测试文件对 514 个源文件，财务计价/导入/批量审批核心路径 0 测试 | 否 |

eslint 规则 top：`no-explicit-any` 570、`react-hooks/exhaustive-deps` 95、`react-refresh/only-export-components` 38、`no-loss-of-precision` 4。

`any` 实际分布（排除生成物 types.ts）：483 处；top：PartnerHierarchyManagement 32、useExcelImportWithUpdate 21、FleetManagerConfig 15、UserManagement 14。

## 3. 构建产物

| 项 | 数字 |
|---|---|
| dist 总计 | 5.2 MB |
| JS 总大小 | 4.44 MB / 188 个 chunk |
| 最大 chunk | `react-vendor` 1243 KB |
| 次大 | `xlsx-vendor` 415 KB、`main` 141 KB |
| 页面级 chunk | 60–110 KB（懒加载生效） |

首屏引用：main + react-vendor + date-fns-vendor + supabase-vendor + badge。

## 4. 数据层一致性

| 项 | 数字 |
|---|---|
| 用 @tanstack/react-query 的文件 | 22 |
| 用 useEffect 手写请求的文件 | 190 |
| → 数据获取两套模式并存，8.6:1 偏向手写 | |

## 5. CI / 交付

- `.github/workflows/deploy.yml` 存在，但**无 lint、无覆盖率门禁**；三个部署步骤全部 `continue-on-error: true`（部署失败 CI 仍绿），无健康检查、无自动回滚。
- 无 husky / pre-commit hook（`.git/hooks` 仅 sample）。
- 最近 100 次提交中 `auto:` 自动提交 4 次（未经验证改动可直接进 main 并被 CF Pages 发布）。

## 6. 密钥与配置（涉密，已核实）

- **`.env`、`.env.local`、`.env.bak-20261206` 均已入库**，且 `.gitignore` 用 `!.env` `!.env.local` **显式取消忽略**。
- `.env` 内含真实 `VITE_SUPABASE_ANON_KEY`（本地自签，payload 解出 `{"iss":"supabase","ref":"zkzylocal","role":"anon","exp":2051222400}`）、`VITE_WORK_WECHAT_CORPID=ww074db***`、`VITE_APP_URL`。
- 历史提交中永久保留（`git show HEAD:.env` 可读）。
- 仓库还入库了 19 个垃圾文件：`__pycache__/36.cpython-313.pyc`、`temp/_check_*.py` 等。

## 7. RLS 覆盖（静态解析 295 个 migration）

| 项 | 数字 |
|---|---|
| 建表语句涉及唯一表名 | 61（已排除注释噪声） |
| 开启了 RLS 的表 | 43 |
| **未开 RLS** | **18** |

未开 RLS 清单（18）：`billing_types, driver_projects, location_projects, partner_payment_items, invoice_request_details, invoice_records, contract_permissions, contract_owner_permissions, contract_tags, contract_tag_relations, contract_file_versions, contract_access_logs, contract_reminders, contract_numbering_rules, contract_category_permission_templates, external_platforms, function_backup_log, invoice_receipt_records`

> 其中 15 张来自同一个文件 `20250116_update_database_schema_comprehensive.sql`（建表时未配 RLS），后续补齐脚本 `202612121500` 只覆盖了 25 张"业务热表"，合同模块整体和开票明细被漏掉。

其中 **7 张 contract_\* 合同权限表 + invoice_records + billing_types + logistics_partner_costs_dup_bak（成本备份）** 均被前端直接读写（见 `ContractAdvancedPermissions.tsx:111,188,247,283`、`ContractFileManager.tsx:72`、`PaymentInvoiceDetail.tsx:231,489,629`、`MobileScaleRecordForm.tsx:80`）。若无表级 GRANT 限制，登录用户可直改合同权限（自我提权）与开票明细。**是否真可利用取决于库内 GRANT，静态不可判定**。

migration 中显式 `GRANT ... TO anon` 条数：0。

另有补齐脚本 `202612121500_rls_enable_sensitive_tables.sql` 对 25 张敏感表开 RLS + 33 条 policy（含删除 "Authenticated users can manage partners" 等宽策略），工作质量较高。

## 8. Edge Functions 鉴权（口径修正，与 `02-security.md` 对齐）

目录 30 个，**有 `index.ts` 的 27 个**（`delete-user-v2/`、`sync-vehicle-id/` 为空目录）。主审首轮以正则在 29 个目录上扫得"无鉴权 15 个"，安全审计官按逐个读函数体得**完全无认证 16 个**（相差 `pdf-proxy`、`sync-vehicle-tracking-ids`、`get-filtered-payment-requests`，均已复核属实）。以 **16** 为准。

无认证 16 个：
`add-vehicle, baidu-map-key, batch-add-vehicle, bulk-link-logistics, delete-user, get-filtered-payment-requests, get-tracking-token, pdf-proxy, pdf-proxy-simple, process-vehicles-batch, process-vehicles-batch-parallel, qiniu-upload, sync-menu-permissions, sync-vehicle, sync-vehicle-tracking-ids, vehicle-tracking`
另 2 个（`username-login`、`work-wechat-auth`）为设计内登录入口。

**有角色/权限判定的仅 5 个**：`admin-reset-password`、`create-user`、`update-user`、`update-user-password`、`export-excel`。

已人工确认的可用高危（详见 `02-security.md` P0-2/3/4/5）：
- `delete-user/index.ts`：**无任何调用方身份校验** + service_role，按入参 `{userId, hardDelete}` 删用户；`:71` 还硬编码 `admin@example.com` 作为数据接管人。
- `work-wechat-approval/index.ts:82-85,205-232`：`action==='callback'` 分支改用 service_role，**仅取 `sp_no`+`approve_status` 直改 `payment_requests.status`，无 msg_signature 校验、无状态机、无防重放**；`config.toml:10` 该函数 `verify_jwt=false`。→ 外部可把任意待审付款单置为 approved。
- `sync-menu-permissions/index.ts`：无鉴权 + service_role，按请求体全量覆盖 `role_permission_templates`（含 admin 模板）→ 公开的提权接口。
- `bulk-link-logistics/index.ts`：无鉴权 + service_role，批量写 `scale_records`/`logistics_records`。

CORS `Access-Control-Allow-Origin: *` 的函数：**24/27**（`bulk-link-logistics`、`get-filtered-payment-requests`、`log-contract-access` 未设，行为不一致）。
无一个函数使用 `has_function_permission`（权限校验只在数据库函数层）。

## 9. 数据库函数与 RPC 对账（静态解析）

| 项 | 数字 |
|---|---|
| migration 中 CREATE FUNCTION 的函数名 | 301 |
| 被重复定义（≥2 次）的函数 | **98** |
| 定义次数最多 | `get_invoice_request_data` 7 次、`review_expense_application` 6 次、`get_invoice_requests_filtered_1114` 6 次 |
| 前端 `.rpc()` 调用的函数名 | 124 |
| 其中 migration 里找不到定义的 | **41** |
| 其中函数体无任何权限/身份校验的 | **32** |

**41 个"前端调用但 migration 无定义"**（抽样全仓库 SQL 搜索确认无定义，多为 `docs/` 临时补丁后未回写 migration）：
`get_total_receivables, get_monthly_receivables, get_pending_payments, get_pending_invoicing, get_monthly_trends, get_partner_ranking, get_unread_notification_count, generate_payment_request_pdf_data, get_all_used_platforms, get_or_create_locations_from_string, search_project_linked_items, preview_import_with_duplicates_check, preview_driver_project_association, batch_associate_driver_projects, auto_reconcile_by_waybill_1120, driver_add_location, get_user_notifications, get_project_dashboard_data, get_project_trend_by_range, get_all_projects_overview_data, partner_get_theme, partner_set_theme, get_user_contract_permissions, has_contract_permission, get_contract_permissions, get_contract_owner_permissions, get_contract_category_permission_templates, create_contract_permission, update_contract_permission, delete_contract_permission, set_contract_owner_permission, get_contract_permission_stats, get_contract_permission_sync_status, refresh_contract_permission_cache, get_locations_for_geocoding, search_locations_with_geocoding, batch_update_location_geocoding, check_enum_value, add_enum_value, xxx（paymentInvoiceApi 测试占位）, get_all_projects...`

**32 个无校验的写/读函数**（节选高风险写操作）：
`update_logistics_record_via_recalc_1128`（SECURITY DEFINER，改运单并重算成本）、`batch_recalculate_partner_costs_1120`（全量重算成本）、`batch_update_logistics_records`、`preview_delete_waybills`、`batch_recalculate_by_filter_1120`、`accept_dispatch_order`、`reject_dispatch_order`、`get_partner_balance_transactions`、`get_my_salary`。

> **重要限定**：`20261127_13_function_permission_checks.sql` 是一个**运行时动态补丁**——它遍历 `pg_proc`，对不含 `has_function_permission` 的目标函数用 `CREATE OR REPLACE` 注入权限校验。因此上述"函数体无校验"是**静态文本状态**，线上库可能已被注入。真实状态必须 `pg_get_functiondef` 连库复核（SQL 见第 11 节）。这同时也是本项目最大的可重现性缺陷：**migration 不是事实源，线上库才是**。

## 10. 六个财务页重复度（量化）

| 页面 | 行数 | const 数 | import 数 |
|---|---|---|---|
| PaymentInvoice | 3048 | 104 | 34 |
| PaymentRequest | 2687 | 118 | 31 |
| PaymentAudit | 2519 | 150 | 35 |
| InvoiceAudit | 2470 | 97 | 32 |
| InvoiceRequestManagement | 2344 | 96 | 31 |
| PaymentRequestsList | 2323 | 144 | 34 |
| 合计 | **15,391** | | |

函数名 Jaccard 相似度（>30% 才列出）：
- PaymentAudit ↔ PaymentRequestsList **79.3%**（共同函数 130 个）
- InvoiceAudit ↔ PaymentInvoice **67.5%**（81）
- InvoiceAudit ↔ InvoiceRequestManagement 55.6%（69）
- PaymentInvoice ↔ InvoiceRequestManagement 52.7%（69）

## 11. 待连库复核（静态不可判定）

```sql
-- 线上真实函数体是否已被动态注入权限校验
SELECT p.proname,
       p.prosrc ~ 'has_function_permission' AS has_check,
       length(p.prosrc) AS body_len
FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public' AND p.proname IN (
  'update_logistics_record_via_recalc_1128','batch_recalculate_partner_costs_1120',
  'batch_update_logistics_records','accept_dispatch_order');

-- anon / authenticated 对未开 RLS 表是否有表级权限
SELECT table_name, grantee, string_agg(privilege_type,',') AS privs
FROM information_schema.role_table_grants
WHERE table_schema='public'
  AND grantee IN ('anon','authenticated')
  AND table_name IN ('contract_permissions','invoice_records','billing_types',
                     'logistics_partner_costs_dup_bak','partner_payment_items')
GROUP BY 1,2;

-- 41 个"migration 缺失"的 RPC 是否存在于线上
SELECT proname FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace
WHERE n.nspname='public' AND proname IN ('get_total_receivables','partner_set_theme','has_contract_permission','get_project_dashboard_data');
```

## 12. 复现命令

```bash
cd /e/shipment-data-view
npx tsc --noEmit -p tsconfig.app.json                 # exit 0
npx vitest run                                        # 164 passed
npx eslint src --format json                          # 582 error / 135 warn
node /tmp/stat.mjs /tmp/rpc.mjs /tmp/rls.mjs /tmp/perm.mjs /tmp/fnscan2.mjs /tmp/sim.mjs
git ls-files | grep -E '^\.env'                       # .env 已入库
```
