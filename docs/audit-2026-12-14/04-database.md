# 04 · 数据库与 SQL 迁移质量审核报告

- 审核对象：`/e/shipment-data-view`
- 数据库：本地 PostgreSQL `zkzylogistics`（容器 `zkzy-rest`，PostgREST 端口 3012）
- 审核范围：`supabase/migrations/` 下 **293 个 `.sql` + `backup/` 2 个**，共 **69,403 行**；`src/integrations/supabase/types.ts`（8,634 行，库生成物）；`src/**` 下 514 个前端源文件
- 审核方式：**只读静态解析**（正则 + 括号平衡 + `$tag$` dollar-quote 剥离），未连接数据库、未执行任何 DDL/DML
- 统计口径说明：任务书给出「295 个 / 69,698 行」，实测 295 个文件（含 backup 2 个）、69,403 行，差异来自空行与 `wc` 口径，不影响结论
- 分析脚本（**均未写入仓库**，仅存于 `C:/tmp/`）：`parse-migrations.js`（函数/表/索引/视图/FK/RLS 全量抽取 → `db-audit.json`）、`parse-schema2.js`（建表列/主键/外键/ALTER 解析 → `schema2.json`）、`find-inserts.js`（硬编码数据）、`check-policy-replay.js`（策略幂等）、`check-secdef.js`（SECURITY DEFINER → `secdef.json`）、`check-overloads.js`（存活重载）、`extract-rpc2.js`（RPC 三方差集）、`split.js`/`d3.js`（types.ts 差集）

> 标注约定：凡需连库才能确认的结论统一标 `[未验证-需连库]`；所有静态结论均给出 `migration 文件:行号`。

---

## 一、结论摘要

| 维度 | 实测结果 | 判定 |
|---|---|---|
| 迁移文件 / 行数 | 293 + backup 2 = 295 个；69,403 行 | 与任务书一致 |
| `CREATE [OR REPLACE] FUNCTION` 定义次数 | **446 次** | — |
| 唯一函数名 | **301 个** | — |
| 唯一签名 | **319 个** | — |
| 同名重复定义的函数 | **96 个名，涉及 241 次定义** | ❌ 严重 |
| 同签名（真重复定义）的函数 | **93 个签名，涉及 220 次定义** | ❌ 严重 |
| 仍并存的多签名重载（从未 DROP） | **5 个函数** | ⚠️ 有风险 |
| 前端调用但迁移中不存在的 RPC | **40 条**（28 条库内漂移 + 12 条疑似真缺失） | ❌ P0/P1 |
| 迁移中存在但前端从不调用的函数 | **213 个**（其中 61 个带版本后缀死副本） | ⚠️ P2 |
| `types.ts` 函数（库终态） | **456 个**；其中 **220 个迁移中无定义** | ❌ 不可重放 |
| `CREATE TABLE` | **61 张**，全部有主键 | ✅ |
| 外键约束 | 86 处引用、**仅 20 个唯一约束**（大量重复 ADD） | ⚠️ |
| 关联列无外键 | **41 个** | ❌ P1 |
| 索引 | 111 个定义 / **104 唯一名 / 5 组重名**；**34 张表零索引** | ❌ P1 |
| 视图绕过 RLS | **1 个**（`partners_hierarchy_view`） | ❌ P1 |
| 未启用 RLS 的表 | **18 张**（含全部发票/收款明细表） | ❌ P1 |
| `SECURITY DEFINER` 未固定 `search_path` | **50 个 / 255 个** | ❌ P1 |
| 无 `IF NOT EXISTS` 的 `CREATE INDEX` | **21 条** | ⚠️ P2 |
| `DELETE FROM` 无 `WHERE`（语句级） | **0 条**（初版启发式误报 76 条，已修正） | ✅ |

**五条核心结论：**

1. **迁移链不可重现。** 从零重放 295 个脚本**无法**得到当前库终态：`types.ts` 中 220 个函数在迁移里没有定义；另有 4 个无时间戳前缀脚本会以字母序排到所有时间戳脚本之前，破坏依赖顺序。
2. **同名多版本函数是系统性历史债。** 96 个函数名被重复定义 241 次；`get_invoice_request_data` 定义 7 次、`review_expense_application` 与 `get_invoice_requests_filtered_1114` 各 6 次。前端**只调用最新后缀版本，从不调用无后缀 base 名**（与仓库自带 `function_version_check_report.md` 说法一致，已实测印证）。
3. **前端有 12 个 RPC 在库中根本不存在**（`partner_get_theme`、`get_contract_permissions` 等），这些页面/功能在运行时必然报 `function not found`，属 P0。
4. **安全基线不完整。** `partners_hierarchy_view` 未设 `security_invoker`，以 definer 身份运行绕过底层表 RLS；18 张表（含 `invoice_records`、`invoice_request_details`、`invoice_receipt_records`、`partner_payment_items` 及整套 contract 表）从未 `ENABLE ROW LEVEL SECURITY`；50 个 `SECURITY DEFINER` 函数未 `SET search_path`，存在 search_path 注入面。
5. **索引策略失衡。** 34 张表零索引，同时 `logistics_partner_costs` / `logistics_records` 上存在同名重复索引（`idx_logistics_records_invoice_status` 被建 3 次），且 `logistics_records.chain_id`、`created_at`、`payment_requests.request_id` 等高频关联/排序字段无有效索引。

---

## 二、函数重复定义 Top 20

统计方法：解析全部 `CREATE [OR REPLACE] FUNCTION`，按「函数名」聚合定义次数；「签名数」表示该名下并存的不同参数签名个数（>1 即为重载）。最后一列为**最后一次定义**所在文件与行号（行号为 `CREATE` 关键字行）。

| # | 函数名 | 定义次数 | 签名数 | 最后定义 |
|---|---|---|---|---|
| 1 | `get_invoice_request_data` | 7 | 3 | `20251029_fix_invoice_request_data_sort_by_auto_number.sql:15` |
| 2 | `review_expense_application` | 6 | 1 | `20251125_add_expense_approval_notifications_step2.sql:5` |
| 3 | `get_invoice_requests_filtered_1114` | 6 | 1 | `20251114_merged_all_receipt_and_balance_functions.sql:1332` |
| 4 | `driver_quick_create_waybill` | 5 | 3 | `20251110_unify_driver_waybill_number_format.sql:8` |
| 5 | `get_payment_requests_filtered` | 4 | 3 | `update_payment_requests_filter_with_all_params.sql:26` |
| 6 | `driver_manual_create_waybill` | 4 | 3 | `20251110_unify_driver_waybill_number_format.sql:166` |
| 7 | `save_invoice_request` | 4 | 2 | `20251029_add_auto_notes_to_invoice_request.sql:28` |
| 8 | `submit_expense_application` | 4 | 2 | `20251108_fix_expense_application_receipt_photos_type.sql:8` |
| 9 | `void_invoice_request` | 4 | 1 | `20251028_restore_logistics_records_invoice_status.sql:41` |
| 10 | `get_invoice_requests_filtered` | 4 | 1 | `20251112_add_loading_date_range_and_payable_cost_to_invoice_requests_filtered.sql:26` |
| 11 | `batch_import_logistics_records_with_update` | 4 | 1 | `20251122_fix_batch_import_add_locations.sql:10` |
| 12 | `update_project_chains_incremental` | 4 | 1 | `20251120_fix_update_project_chains_add_unit_price.sql:9` |
| 13 | `auto_calculate_cost_from_unit_price_1120` | 4 | 1 | `20251122_fix_manual_mode_preserve_user_input.sql:11` |
| 14 | `create_dispatch_order` | 3 | 2 | `20251125_add_dispatch_notifications.sql:119` |
| 15 | `update_logistics_record_via_recalc_1120` | 3 | 2 | `20251120_simple_fix_drop_and_recreate.sql:17` |
| 16 | `cancel_payment_status_for_waybills` | 3 | 1 | `20250122_fix_sql_from_clause_errors.sql:14` |
| 17 | `set_payment_status_for_waybills` | 3 | 1 | `20250122_fix_sql_from_clause_errors.sql:135` |
| 18 | `rollback_payment_status_for_waybills` | 3 | 1 | `20250122_fix_sql_from_clause_errors.sql:80` |
| 19 | `get_payment_request_data` | 3 | 1 | `20251029_fix_payment_request_data_sort_by_auto_number.sql:15` |
| 20 | `batch_import_logistics_records` | 3 | 1 | `20250205_restore_batch_import_with_timezone_and_array_fixes.sql:15` |

### 2.1 同签名「硬重复」（同一函数体被反复覆盖）

以下签名被 **≥4 次** 以相同参数重定义，每次都是全量覆盖，属纯冗余（旧版本已无意义，但仍占用历史 444 行的迁移体积与审计认知成本）：

| 次数 | 签名 |
|---|---|
| 6× | `review_expense_application(uuid,boolean,text)` |
| 6× | `get_invoice_requests_filtered_1114(text,text,text,date,text,uuid,text,text,text,uuid,integer,integer,integer,integer)` |
| 4× | `void_invoice_request(uuid,text)` |
| 4× | `get_invoice_requests_filtered(text,text,text,date,text,text,text,text,text,integer,integer)` |
| 4× | `batch_import_logistics_records_with_update(jsonb,boolean)` |
| 4× | `update_project_chains_incremental(uuid,jsonb,jsonb[],uuid[])` |
| 4× | `auto_calculate_cost_from_unit_price_1120()` |

### 2.2 仍并存的多签名重载（从未 DROP，最危险）

同名重载在 PostgREST 下会**按实参类型选函数**，前端传参类型一旦变化就可能静默命中旧逻辑：

| 函数 | 并存的签名数 | 说明 |
|---|---|---|
| `driver_manual_create_waybill` | 3 | 参数顺序/类型差异极大（`uuid,text,text,...` vs `uuid,numeric,uuid,...`） |
| `get_finance_reconciliation_by_partner_1116` | 2 | — |
| `complete_invoice_request` | 2 | — |
| `submit_expense_application` | 2 | `(date,text,numeric,text,jsonb)` vs `(date,text,numeric,text,text[])`，`jsonb`→`text[]` 语义不同 |
| `get_effective_quantity_for_record_1120` | 2 | — |

### 2.3 迁移链可重现性判定

**结论：不可重现。** 依据：

1. **函数缺口**：`types.ts` 声明 456 个函数，迁移只定义 301 个唯一名 → **220 个函数（如 `get_project_dashboard_data_v8`、`save_project_with_chains_bak`、`get_logistics_summary_and_records_bak`、`batch_import_logistics_records_1112`）在迁移中查无定义**，只能来自手工在库上执行或已删除的脚本。
2. **顺序风险**：4 个脚本无时间戳前缀，字母序会排到所有 `2025xxxx` 迁移之前，导致其对已存在表的 `ALTER` 失败：
   - `supabase/migrations/add_performance_indexes.sql`
   - `supabase/migrations/rollback_performance_indexes.sql`
   - `supabase/migrations/update_payment_requests_filter_with_all_params.sql`
   - `supabase/migrations/导出运单管理函数_完整版.sql`（中文文件名，排序更不可控）
3. **幽灵对象**：迁移中出现 `payment_items`、`v_p_policy_count`、`*_backup_20251101/03`、`internal_vehicle_driver_history` 等对象被 `ALTER`/`DROP`/`GRANT` 引用，但**从未被 `CREATE TABLE`**，说明这些对象是在库上手工建的。
   - 例：`202612121500_rls_enable_sensitive_tables.sql:168/343` 对 `payment_items`、`v_p_policy_count` 启用 RLS。
4. `CREATE OR REPLACE` 同名同签名的部分本身是幂等的（可重复执行），这一层没问题；问题在于**依赖顺序与缺失脚本**，而非语法。

---

## 三、RPC 对不上账的两张差集表

三方数据源：前端 `.rpc('x')` 提取 **128 个**真实调用名（含 4 处动态调用：`src/hooks/usePartnerScope.ts:167`、`src/lib/supabase-helpers.ts:61`、`src/partner/api.ts:212`、`src/services/paymentInvoiceApi.ts:93`）；迁移唯一函数名 **301 个**；`types.ts` **456 个**。

### 表 A：前端调用、但迁移中不存在（40 条）

#### A-1 库内漂移：迁移无、但 `types.ts` 有（28 条）——**当前能跑，但迁移不可重放**

> 说明：这些函数确实存在于运行库（否则 `types.ts` 不会生成），但没有任何 migration 创建它们 → 换环境重建时这些功能全部失效。

`add_enum_value`、`batch_associate_driver_projects`、`batch_update_location_geocoding`、`check_enum_value`、`create_contract_permission`、`driver_add_location`、`get_all_projects_overview_data`、`get_all_used_platforms`、`get_contract_owner_permissions`、`get_contract_permission_stats`、`get_filtered_logistics_records_fixed`、`get_locations_for_geocoding`、`get_monthly_receivables`、`get_monthly_trends`、`get_or_create_locations_from_string`、`get_partner_ranking`、`get_pending_invoicing`、`get_pending_payments`、`get_project_dashboard_data`、`get_project_trend_by_range`、`get_total_receivables`、`get_unread_notification_count`、`get_user_contract_permissions`、`get_user_notifications`、`preview_driver_project_association`、`preview_import_with_duplicates_check`、`search_locations_with_geocoding`、`search_project_linked_items`

#### A-2 真缺失：迁移与 `types.ts` 均无（12 条）——**调用必然 `function not found`，P0**

| RPC 名 | 前端调用位置（示例） |
|---|---|
| `partner_get_theme` | `src/partner/App.tsx:100`、`src/partner/Login.tsx:46` |
| `partner_set_theme` | `src/partner/` 主题切换处 |
| `has_contract_permission` | 合同权限守卫 |
| `get_contract_permissions` | 合同权限查询 |
| `update_contract_permission` / `delete_contract_permission` / `set_contract_owner_permission` | 合同权限 CRUD |
| `get_contract_permission_sync_status` / `refresh_contract_permission_cache` | 合同权限缓存同步 |
| `get_contract_category_permission_templates` | 合同分类权限模板 |
| `generate_payment_request_pdf_data` | 付款申请 PDF |
| `auto_reconcile_by_waybill_1120` | 按运单自动对账（注意：迁移仅有 `_1116` 版 `auto_reconcile_by_waybill_1116`，见 §2） |

> 注：`partner_get_theme` / `partner_set_theme` 缺失意味着**合作伙伴端登录与主题功能整体不可用**，影响面最大，应最先修复。

### 表 B：迁移中存在、但前端从不调用（213 条）

其中**带版本后缀的死副本 61 个**（同一 base 的旧版本，前端只调最新版），构成主要噪声：

| base 函数 | 迁移中并存的版本 | 前端实际调用 |
|---|---|---|
| `get_invoice_requests_filtered` | `_1113` / `_1114` / `_1115` / `_1116` / `_1120` / 无后缀 | 仅 `_1120` |
| `get_payment_requests_filtered` | `_1113` / `_1116` / 无后缀 + `_v2_1122` | 仅 `_1122` |
| `get_payment_request_data` | `_1113` / `_1116` / `_1122` / 无后缀 | 仅 `_1122` |
| `get_all_filtered_record_ids` | `_1115` / `_1116` / `_1120` / 无后缀 | 仅 `_1201`（`src/pages/BusinessEntry/hooks/useAllFilteredRecords.ts`） |
| `get_logistics_summary_and_records_enhanced` | `_1115` / `_1116` / `_1120` / 无后缀 | 无（疑似已被 `_1201` 系取代） |
| `get_finance_reconciliation_by_partner` | `_1115` / `_1116` / 无后缀 | 无 |
| `auto_reconcile_by_waybill` | `_1116`（前端却调 `_1120`，见 A-2） | 断链 |

其余 152 个为：触发器函数、内部 helper（`maintain_partner_hierarchy`、`update_updated_at_column`、`check_logistics_record_deletion` 等），以及未被任何页面引用的报表函数。**建议**：对 61 个版本死副本在下一版迁移中显式 `DROP FUNCTION IF EXISTS`，避免 PostgREST schema cache 膨胀与误调用。

### 表 C（附）：迁移有、`types.ts` 无（65 个）

多为触发器/内部函数（`trigger_*`、`update_updated_at_column`），被 `DROP` 后未重建但仍在迁移文本中，说明迁移记录与库终态已双向漂移。`[未验证-需连库]` 需在库上 `SELECT proname FROM pg_proc WHERE pronamespace='public'::regnamespace` 才能拿到权威存活名单。

---

## 四、表与约束清单

### 4.1 表

- `CREATE TABLE` 共 **61 张**，**0 张缺主键**（初版解析误报 20 张，经复核为把 `ALTER TABLE`/`COMMENT ON` 引用的幽灵表计入，已修正）。
- 无 `created_at`（6 张）：`operation_logs`、`partner_payment_items`、`user_roles`、`contract_file_versions`、`function_backup_log`、`partner_balance`
- 无 `updated_at`（27 张）：审计类与关系表普遍缺失，影响增量同步与缓存失效判断。

### 4.2 金额字段精度（原线索「用 float/double」**不成立**）

- 44 个金额类列，**0 个使用 `float`/`double`/`real`** —— 该线索未获证实。
- 但**精度不统一**：`numeric(15,2)`×13、`numeric(10,2)`×12、`numeric(12,2)`×5、`numeric(5,4)`×2（`tax_rate`）、`numeric(5,2)`×1（`commission_rate`）、**裸 `numeric`×1**。
- 唯一裸 `numeric`：`invoice_request_details.amount`（`20250116_update_database_schema_comprehensive.sql` 内的建表体），无小数位约束，跨表汇总时可能出现 `0.000001` 级尾差。

### 4.3 外键

- 86 处 `REFERENCES`，去重后**仅 20 个唯一约束** → 同一外键在多份迁移中被反复 `ADD CONSTRAINT`（未加 `IF NOT EXISTS` 判断的 `ADD CONSTRAINT` 重放会直接报错，见 §6）。
- **用户身份来源不统一（非“悬空”，此处更正初判）**：
  - **11 个**外键指向 `public.profiles(id)`（如 `20250116_update_database_schema_comprehensive.sql:409/426/438`、`20261127_02_user_partners.sql:64`）
  - **8 个**外键指向 `auth.users(id)`（`20250131_add_reconciliation_to_partner_costs.sql:11`、`20251104_step4_driver_data_isolation.sql:31`、`20251106_add_driver_user_association.sql:11`、`20251114_merged_all_receipt_and_balance_functions.sql:29/38/66/70/114`）
  - `auth.users` 在 Supabase 中真实存在，故**不是悬空外键**；但两套用户外键混用会导致删除/同步语义不一致（`auth.users` 无法级联到 `profiles`），列为 P2。

### 4.4 无外键的关联列（41 个，孤儿数据风险）

关键项：

| 列 | 位置 | 风险 |
|---|---|---|
| `logistics_records.payment_request_id` | `20250116_..._comprehensive.sql:217` | 删付款申请后运单仍指向幻影 ID |
| `logistics_records.invoice_request_id` | 同上 `:218` | 同上 |
| `payment_requests.request_id`（text） | 同上 `:257` | 指向运单号但无常量约束 |
| `partner_balance_transactions.related_cost_id` | `20261127_04_fix_balance_double_deduct.sql:103` | 余额流水与成本脱钩 |
| `dispatch_orders.fleet_manager_id` | `20251108_create_dispatch_system.sql:15` | 车队经理删除后调度单悬空 |
| `internal_drivers.user_id` / `internal_vehicles.user_id` | `20251104_step2_create_tables.sql:345` 等 | 司机/车辆与账号弱关联 |

完整 41 列清单见 `C:/tmp/schema2.json` 的 `noFkAssoc` 字段。**CHECK 约束仅 6 处**（`menu_config_parent_check`、`internal_driver_expense_applications.valid_status/valid_amount`、`internal_vehicle_change_applications.valid_change_status`、`dispatch_orders.valid_dispatch_status`、`user_partners.relation`），状态枚举基本靠应用层保证。

---

## 五、索引与建议 DDL

### 5.1 现状

- 111 个索引定义，**104 个唯一名，5 组重名**：
  - `idx_logistics_records_invoice_status` ×3
  - `idx_logistics_partner_costs_invoice_status` ×3
  - `idx_logistics_partner_costs_payment_status` ×2
  - `idx_pbt_related_cost_id` ×2
  - `uk_pbt_reverse_cost` ×2
- **34 张表零索引**：`billing_types, locations, projects, partner_bank_details, partner_chains, driver_projects, location_projects, partner_payment_items, payment_records, invoice_request_details, invoice_records, profiles, user_roles, role_permission_templates, contracts, contract_permissions, contract_owner_permissions, contract_tags, contract_tag_relations, contract_file_versions, contract_access_logs, contract_reminders, contract_numbering_rules, contract_category_permission_templates, import_templates, import_field_mappings, import_fixed_mappings, external_platforms, scale_records, notifications, permission_audit_logs, saved_searches, function_backup_log, partner_balance`
- **高频字段缺失**：
  - `logistics_records` 有 17 个索引，但 **`chain_id` 从不做首列**（仅 `idx_logistics_records_duplicate_check` 第 2 列）、**`created_at` 完全无索引** → 列表默认按时间倒序必全表排序。
  - `payment_requests` 只有 `(status)`、`(created_at)`，**`request_id` 无索引**（该列是主要查询键）。
  - `payment_records`、`invoice_records`、`invoice_request_details`、`partner_payment_items` **零索引**，但其 `request_id`/`invoice_request_id` 是 join 主键。
  - `logistics_partner_costs.logistics_record_id` 已有索引 ✅（但同一列建了 2 个不同名索引）。
- **业务唯一键缺失**：`logistics_records.auto_number`、`invoice_requests.request_number`、`payment_requests.request_id`、`invoice_records.invoice_number`、`internal_vehicles.license_plate` 均**无 UNIQUE**，存在重复单号风险。

### 5.2 建议 DDL（生产环境请加 `CONCURRENTLY` 并在事务外执行）

```sql
-- ① 运单表高频过滤/排序（补齐 chain_id 首列 + created_at）
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_lr_chain_id
  ON public.logistics_records (chain_id);
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_lr_created_at
  ON public.logistics_records (created_at DESC);
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_lr_project_created
  ON public.logistics_records (project_id, created_at DESC);

-- ② 运单↔付款/发票申请回指
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_lr_payment_request
  ON public.logistics_records (payment_request_id) WHERE payment_request_id IS NOT NULL;
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_lr_invoice_request
  ON public.logistics_records (invoice_request_id) WHERE invoice_request_id IS NOT NULL;

-- ③ 支付/发票主查询键
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_pr_request_id
  ON public.payment_requests (request_id);
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_ir_request_number
  ON public.invoice_requests (request_number);

-- ④ 零索引明细表（join 键）
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_ird_invoice_request
  ON public.invoice_request_details (invoice_request_id);
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_invr_invoice_request
  ON public.invoice_records (invoice_request_id);
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_ppitems_payment_request
  ON public.partner_payment_items (payment_request_id);

-- ⑤ 其他零索引核心表
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_notifications_user_read
  ON public.notifications (user_id, is_read, created_at DESC);
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_contracts_user_status
  ON public.contracts (user_id, status);
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_scale_records_user_created
  ON public.scale_records (user_id, created_at DESC);
CREATE INDEX CONCURRENTLY IF NOT EXISTS idx_saved_searches_user
  ON public.saved_searches (user_id);

-- ⑥ 业务唯一键（先清洗重复数据再建）
CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS uk_lr_auto_number
  ON public.logistics_records (auto_number);
CREATE UNIQUE INDEX CONCURRENTLY IF NOT EXISTS uk_ir_request_number
  ON public.invoice_requests (request_number);
```

> 同时建议删除 5 组重复索引，保留列顺序最合理的一个；`CONCURRENTLY` 不可在事务块中执行（`add_performance_indexes.sql` 已正确未包裹 `BEGIN`，可作为范式）。

---

## 六、视图与 RLS 交互

| 视图 | `security_invoker` | 结论 |
|---|---|---|
| `logistics_records_view` | ✅ `true`（`20261127_10_rls_hardening.sql:23`） | 走调用者权限，受 RLS 约束 |
| `logistics_records_status_summary` | ✅ `true`（同文件 `:24`） | 同上 |
| `v_my_settlement` | ✅ `true`（`20261127_06_partner_rls.sql:27`） | 同上 |
| **`partners_hierarchy_view`** | ❌ **缺省（definer 语义）** | ⚠️ **以 owner 身份运行，绕过底层表 RLS**，`20250121_add_partner_unlimited_hierarchy.sql:324`、`20250122_update_hierarchy_to_owner_only.sql:266` 两处定义均未设 |

其余 4 个视图同样需 `[未验证-需连库]` 用 `SELECT relname, reloptions FROM pg_class WHERE relkind='v'` 确认是否显式设了 `security_invoker`。

**RLS 覆盖缺口（18 张表从未 `ENABLE ROW LEVEL SECURITY`）：**
`billing_types, driver_projects, location_projects, partner_payment_items, invoice_request_details, invoice_records, contract_permissions, contract_owner_permissions, contract_tags, contract_tag_relations, contract_file_versions, contract_access_logs, contract_reminders, contract_numbering_rules, contract_category_permission_templates, external_platforms, function_backup_log, invoice_receipt_records`

最新补丁 `202612121500_rls_enable_sensitive_tables.sql` 只覆盖了 25 张表（`menu_config`、`notifications`、`partners`、`profiles` 等），**未包含上述任何一张发票/收款/合同明细表**。这意味着通过 PostgREST 用 anon/authenticated key 可直读这些表 → 敏感财务数据越权读取，P1（若 anon 可达则升 P0，需 `[未验证-需连库]` 确认 grant）。

**`SECURITY DEFINER` 基线**：255 个最终 `SECURITY DEFINER` 函数中 **50 个未 `SET search_path`**，典型：
`get_current_driver_id`（`20251110_fix_get_current_driver_id.sql:9`）、`submit_expense_application`（`20251108_fix_expense_application_receipt_photos_type.sql:8`）、`get_internal_drivers`（`20251104_step2_create_tables.sql:174`）、`link_user_to_driver`（`20251104_step4:510`）、`approve_vehicle_change`（`20251104_step5:226`）。全清单见 `C:/tmp/secdef.json`。

---

## 七、迁移卫生

| 检查项 | 结果 | 证据 |
|---|---|---|
| `DROP TABLE` 无 `IF EXISTS` | **3 条** | `202612121310_security_grants_G5_drop_backup_tables.sql:27-29` |
| `TRUNCATE` | **1 条** | `20251103_create_dynamic_menu_system.sql:132`（`TRUNCATE public.menu_config`，其后完整重建，且被 `BEGIN` 包裹，可控） |
| `DELETE FROM` 无 `WHERE`（语句级） | **0 条** | 初版按行启发式误报 76 条（plpgsql 内跨行 `DELETE`/`WHERE`），按 `;` 切语句后全文校验 → 真实为 0 |
| `CREATE INDEX` 无 `IF NOT EXISTS` | **21 条** | `20251104_step2_create_tables.sql:81-84,381-385,438-440`（12）、`20251104_step4_driver_data_isolation.sql:205-207,431-432`（5）、`20251104_step5_vehicle_change_approval.sql:86-87`（2）、`20251104_step6_driver_quick_entry.sql:38-39`（2） |
| `CREATE POLICY` 重名 | 139 条 / 125 唯一 / **14 组重名** | 绝大多数前置 `DROP POLICY IF EXISTS`（如 `20251110_fix_rls_recursion.sql:96-101`），幂等写法基本正确 |
| `DROP FUNCTION` | 128 次 | 说明确实在“打补丁式”迭代 |
| 硬编码生产/业务数据 | **4 处** | ① `20251104_insert_internal_test_data.sql`（706 行，8 处 `INSERT INTO internal_*` 测试数据）② `20261127_07_partner_chain_owner.sql:116`（写入种子合作方 `'中科'`）③ `202612121320_fix_partner_balance_history.sql:27`（回填余额流水）④ `202612121800_fix_partner_balance_reconcile.sql:232`（对账回填） |

> ②③④ 属“用迁移夹带数据订正”，在干净环境重放时会把测试数据/特定业务方写进库，应在 `supabase/seed.sql` 或运维脚本中剥离。

---

## 八、缺陷清单（P0 / P1 / P2）

### P0 — 阻断功能 / 数据不可恢复

| # | 缺陷 | 证据 | 影响 |
|---|---|---|---|
| P0-1 | 12 个前端调用的 RPC 在库中完全不存在 | 见 §3 A-2；`partner_get_theme` 调用点 `src/partner/App.tsx:100`、`src/partner/Login.tsx:46` | 合作伙伴端登录/主题、合同权限体系、付款 PDF 生成直接报错 |
| P0-2 | 220 个库内函数在迁移中无定义，迁移链不可从零重放 | `types.ts` 456 vs 迁移 301；`get_project_dashboard_data_v8`、`save_project_with_chains_bak` 等 | 灾难恢复/新环境部署后大量功能缺失，且无脚本可补 |
| P0-3 | 同一 base 函数并存 5 个版本且前端调用的 `_1120` 与迁移最终的 `_1116` 不一致 | `auto_reconcile_by_waybill`：前端 `_1120`（A-2 缺失），迁移仅 `_1116`；`get_all_filtered_record_ids` 前端 `_1201`，迁移最新 `_1120` | 自动对账、筛选 ID 等核心链路版本错配，行为不可预期 |

### P1 — 安全 / 一致性 / 严重性能

| # | 缺陷 | 证据 |
|---|---|---|
| P1-1 | `partners_hierarchy_view` 未设 `security_invoker`，绕过 RLS | `20250121_add_partner_unlimited_hierarchy.sql:324`、`20250122_update_hierarchy_to_owner_only.sql:266` |
| P1-2 | 18 张表未启用 RLS，含全部发票/收款明细 | 见 §6；`202612121500_rls_enable_sensitive_tables.sql` 未覆盖 |
| P1-3 | 50 个 `SECURITY DEFINER` 未固定 `search_path` | `20251110_fix_get_current_driver_id.sql:9`、`20251108_fix_expense_application_receipt_photos_type.sql:8`、`20251104_step2_create_tables.sql:174` 等 |
| P1-4 | 41 个关联列无外键/CHECK，孤儿数据无约束 | `logistics_records.payment_request_id/invoice_request_id`（`20250116_..._comprehensive.sql:217-218`）、`payment_requests.request_id`（`:257`） |
| P1-5 | 34 张表零索引 + 高频字段缺索引，且同列重复建索引 | 见 §5.1；`payment_records`/`invoice_records` 零索引；`idx_logistics_records_invoice_status` ×3 |
| P1-6 | 业务单号无 UNIQUE，可能重复 | `logistics_records.auto_number`、`invoice_requests.request_number`、`internal_vehicles.license_plate` |
| P1-7 | 3 条 `DROP TABLE` 无 `IF EXISTS`，重放会中断 | `202612121310_security_grants_G5_drop_backup_tables.sql:27-29` |
| P1-8 | 4 个无时间戳脚本破坏迁移顺序；幽灵表无 `CREATE` | `add_performance_indexes.sql`、`rollback_performance_indexes.sql`、`update_payment_requests_filter_with_all_params.sql`、`导出运单管理函数_完整版.sql`；`payment_items`（`202612121500_...:168`） |

### P2 — 可维护性 / 技术债

| # | 缺陷 | 证据 |
|---|---|---|
| P2-1 | 96 个函数名重复定义 241 次，61 个版本后缀死副本无人调用 | 见 §2、§3 表 B |
| P2-2 | 5 个函数存在未清理的多签名重载，调用语义不确定 | 见 §2.2 |
| P2-3 | 金额精度混乱（10/12/15 位混用），`invoice_request_details.amount` 为裸 `numeric` | `20250116_update_database_schema_comprehensive.sql` 建表体 |
| P2-4 | 21 条 `CREATE INDEX` 无 `IF NOT EXISTS`，重放报错 | 见 §7 |
| P2-5 | 5 组重复索引名 / 同列重复索引 | 见 §5.1 |
| P2-6 | 外键混用 `auth.users` 与 `public.profiles` 两套用户主键 | 8 个 vs 11 个，见 §4.3 |
| P2-7 | 6 张表无 `created_at`、27 张无 `updated_at` | 见 §4.1 |
| P2-8 | 迁移夹带测试/业务数据（706 行测试数据 + 3 处业务回填） | `20251104_insert_internal_test_data.sql`、`20261127_07_partner_chain_owner.sql:116`、`202612121320_...:27`、`202612121800_...:232` |
| P2-9 | `TRUNCATE` 无备份保护（虽有 `BEGIN`） | `20251103_create_dynamic_menu_system.sql:132` |

---

## 九、修复优先级建议

1. **立即**：补建 12 个 P0 缺失 RPC（尤其是 `partner_get_theme/partner_set_theme`），确认 `auto_reconcile_by_waybill` 应使用 `_1116` 还是 `_1120` 并统一。
2. **本周**：导出运行库 `pg_proc`/`pg_class` 全量快照，逆向生成缺失的 220 个函数与幽灵表迁移，冻结一次性“基线迁移”后，新迁移只允许增量。
3. **安全**：`partners_hierarchy_view` 加 `security_invoker=true`；18 张表补 `ENABLE ROW LEVEL SECURITY` + policy；50 个 `SECURITY DEFINER` 统一加 `SET search_path = public, pg_temp`。
4. **性能**：按 §5.2 建设索引（`CONCURRENTLY`），清理 5 组重复索引与 61 个死副本函数。
5. **工程化**：给迁移加 CI 校验（禁止无 `IF NOT EXISTS` 的 `CREATE INDEX`/`DROP TABLE`、禁止裸 `INSERT`、禁止无时间戳文件名），并把测试数据迁出 `migrations/`。

*报告生成：db-auditor · 2026-12-14 · 全部结论基于静态解析，标注 `[未验证-需连库]` 处需连接 `zkzylogistics` 复核。*
