# 03 · 财务计算正确性审计（计价 / 结算 / 汇总口径）

- 审计日期：2026-12-14
- 审计方式：只读静态审计 + 本地推演，**未连接线上库、未修改任何代码或数据**
- 审计对象：`/e/shipment-data-view` 的 `supabase/migrations/*.sql` 与 `src/**`
- 取值规则：同一函数存在多次定义时，**以 migrations 中最后一次定义**为准
- 证据规范：每条结论均附 `文件:行`；静态无法确认的标注 `[未验证-需查线上库]`

---

## 1. 结论摘要

| 项目 | 结论 |
|---|---|
| 三法合规性 | **2/3 合规**。`fixed_price` ✔、`tax` ✔（含 `tax_rate=1` 保护）、`profit` ✘（乘的是装货重量而非有效数量） |
| 财务 P0 六条 | **现存 3 条**：P0-b（部分残留）、P0-e（残留 1 个 RPC）、P0-f（未修）；已修：P0-a、P0-c、P0-d（前端在用路径） |
| 缺陷总数 | **P0 × 3，P1 × 5，P2 × 4** |
| 最高风险 | ① `profit` 法在计车链路上按「吨」加价，单运单可放大到 `利润单价×(吨数−1)`；② manual 运单编辑后被翻转成 auto 并按「单价×数量」重算，金额静默漂移；③ 开票申请总额直接取前端 `total_invoiceable`，服务端不复核，可人为虚增应收 |
| 计费字典事实 | 代码字典为 **1=按重量(计重)、2=按车次(计车)、3=按体积(计方)、4=按件(计件)**，计车特判的是 `billing_type_id = 2`（`20251120_add_billing_type_4_by_piece.sql:22-36`、`20251120_fix_effective_quantity_by_billing_type.sql:51-53`）。任务书中「计车(1)」与代码事实不符，本报告以代码为准 |

一句话：计价主链路的 `tax` / `fixed_price` 与计方、计件的「按重量」语义已落地；但 `profit` 的乘数取错字段，且「编辑运单」与「开票申请」两个入口仍可绕过服务端算法改写金额，属实质性错账风险。

---

## 2. 三法实现核对表

最新版本：`20251120_update_all_recalc_functions_to_1120_with_fixed_price.sql`（`recalculate_costs_for_chain_1120` 与 `..._safe_1120` 两份实现逐字相同），以及 `20251120_update_recalculate_functions_support_fixed_price.sql`（`batch_recalculate_partner_costs_1120` / `auto_recalc_on_payable_cost_change_1120`）。四处重复定义，三法分支完全一致（仅缩进不同）。

| 方法 | 铁律公式 | 代码实际 | 位置 | 是否符合 |
|---|---|---|---|---|
| `tax`（默认分支） | `base_amount / (1 − 税率)` | `v_payable_amount := v_base_amount / (1 - v_project_partners.tax_rate);` 且 `tax_rate IS NOT NULL AND tax_rate != 1` 才计算，否则原样返回 | `20251120_update_all_recalc_functions_to_1120_with_fixed_price.sql:131-136`（重复实现：`:310-320`）<br>`20251120_update_recalculate_functions_support_fixed_price.sql:158-163`、`:349-354` | ✔ 符合 |
| `profit` | `base + 利润率 × 有效数量` | `v_base_amount + (COALESCE(profit_rate,0) * v_loading_weight)`；且用「有装货重量」做隐式分支，无重量时退化为 `base + profit_rate`（把费率当绝对值加） | 同文件 `:123-129`（重复 `:305-311`）<br>`20251120_update_recalculate_functions_support_fixed_price.sql:149-156`、`:341-348` | ✘ **不符合**：乘数应为 `v_effective_quantity`，不是 `v_loading_weight` |
| `fixed_price` | `有效数量 × 链路单价` | `v_effective_quantity * v_project_partners.unit_price`，且要求 `effective_quantity > 0 AND unit_price > 0`，否则置 0 | 同文件 `:115-122`（重复 `:297-304`）<br>`..._support_fixed_price.sql:141-148`、`:333-340` | ✔ 符合 |

**有效数量定义（决定计方/计件/计车语义）**

- `20251120_fix_effective_quantity_by_billing_type.sql:51-53`：`IF v_billing_type_id = 2 THEN RETURN 1;` —— 仅计车强制为 1。
- 其余分支按项目 `effective_quantity_type` 取 `loading` / `unloading` / `min_value`（同文件 `:56-80` 区间），即计重(1)、计方(3)、计件(4) **全部按重量计算**，符合铁律「计方/计件实际按重量算」。
- 因此 `fixed_price` 在计车链路 = `1 × 单价`；在计方/计件链路 = `吨位 × 单价`，语义正确。

**`profit` 偏差的金额后果（推演）**

| 场景 | 参数 | 铁律应得 | 代码实得 | 差额 |
|---|---|---|---|---|
| 计车链路 | base=1000，profit_rate=50 元/车，装载 30 吨 | 1000+50×1 = **1050** | 1000+50×30 = **2500** | **+1450（+138%）** |
| 计方链路 | base=1000，profit_rate=2 元/m³，装载 30 吨 | 1000+2×体积 | 1000+2×30 = 1060 | 取决于体积与吨位比，通常高估 |
| 无装货重量 | base=1000，profit_rate=50 | 1000+50×有效数量 | 1000+50 = 1050 | 若有效数量≠1 则低估 |

> 结论：`profit` 是**唯一**与铁律冲突的算法分支，且对计车链路误差最大（按吨而不是按车）。修复只需把两处 `v_loading_weight` 换成 `v_effective_quantity`，并删除「无重量退化」分支（无有效数量时应直接 `base`，而不是 `base + 费率`）。

---

## 3. 财务 P0 六条状态表

| 编号 | 缺陷 | 当前状态 | 证据 |
|---|---|---|---|
| P0-a | 换链路导致成本行翻倍 | **已修** | `20261127_03_fix_chain_change_double.sql`：先 `DELETE FROM logistics_partner_costs`（`:232-233`）→ `UPDATE logistics_records SET chain_id`（`:241-244`）→ `INSERT ... WHERE NOT EXISTS`（`:303-309`）；文件头 `:49-55` 明确声明与原实现的本质区别。回滚脚本会带回缺陷（见该文件头注释） |
| P0-b | 编辑运单金额漂移（manual 反推单价 >0 被 auto 覆盖） | **部分修**：触发器已修，RPC 编辑入口仍漂移 | 已修：`20251122_fix_manual_mode_preserve_user_input.sql:11`（重写 `auto_calculate_cost_from_unit_price_1120`，仅 auto 模式重算）、`:118-124` 重建触发器。<br>残留：`20251202_fix_update_logistics_record_recalc_partner_costs.sql:54` 仍以 `p_unit_price > 0` 判定 auto，`:66` 强制 `ROUND(p_unit_price * v_effective_quantity, 2)`，`:106-109` 回写 `calculation_mode='auto'`；前端又把库内反推单价回传（`src/pages/BusinessEntry/components/LogisticsFormDialog.tsx:812`、`:833`） |
| P0-c | 货主余额重复扣（无 DELETE 回补） | **已修（触发器级）**；余额实数值需查库 | `20261127_04_fix_balance_double_deduct.sql`：新增 `related_cost_id` + 唯一索引 `uk_pbt_reverse_cost`（`:118-120`）+ AFTER DELETE 回补触发器（`:210`）+ UPDATE 差额触发器（`:294`）。`202612121200_security_hardening_trigger.sql:168-169` 实际执行 `DISABLE TRIGGER trigger_recalculate_balance_on_cost_update`，`:160` 重建差额触发器，避免「差额 + 反向」双算。<br>历史修正：`202612121320_fix_partner_balance_history.sql`、`202612121800_fix_partner_balance_reconcile.sql`（含触发器状态断言 `:86-91`）。**线上余额是否已对齐 `[未验证-需查线上库]`** |
| P0-d | 取消付款报错（引用已删表 `partner_payment_items`） | **已修（前端在用路径 `_1126`）**；旧函数残留 | `202612121203_fix_f5_f6_rollback_invoice_approval_cancel_payment.sql:9` 记录原缺陷，`:195` 重写 `void_payment_for_request_1126`，只 UPDATE `payment_requests` / `logistics_records` / `logistics_partner_costs`。<br>残留旧实现仍引用该表：`20250122_add_cancel_payment_function.sql:134`、`20250122_create_payment_cancel_and_rollback_functions.sql:196`；`partner_payment_items` 是否仍存在于线上 `[未验证-需查线上库]`（仓库内无 `DROP TABLE` 记录） |
| P0-e | 5 个 RPC 不存在（前端调 `_1120`，库内只有 `_1114/_1116`） | **4/5 已补**，仍缺 1 个 | 已补：`202612121201_fix_f1_receipt_functions_1120.sql` → `receive_invoice_payment_1120`(`:18`)、`refund_invoice_receipt_1120`(`:176`)、`reconcile_invoice_receipt_1120`(`:335`)、`get_receipt_records_1120`(`:392`)。<br>仍缺：`auto_reconcile_by_waybill_1120` —— 前端 `src/pages/FinanceReconciliation.tsx:679` 调用；全仓库只有 `auto_reconcile_by_waybill_1116`（`20250131_add_auto_reconciliation_function.sql:14`） |
| P0-f | 开票金额由前端传入、服务端不复核 | **未修** | `202612121204_fix_f7_f11_concurrency_locks_and_request_number_retry.sql`：`:560` `ROUND((v_sheet->>'total_invoiceable')::decimal, 2)`、`:597` / `:649` 同样取前端值写 `total_amount`，`:620` 明细金额取前端 `payable_amount`。仅做行锁与状态校验，**未按 DB 内 `SUM(logistics_partner_costs.payable_amount)` 复核** |

> 计数：现存 **3 条**（P0-b 部分、P0-e 部分、P0-f 全量）；已修 **3 条**（P0-a、P0-c、P0-d）。

---

## 4. 缺陷清单

### P0（会直接造成金额错误或资损，建议本次迭代修复）

#### P0-1 `profit` 法按装货重量加价，计车链路金额放大
- 位置：`supabase/migrations/20251120_update_all_recalc_functions_to_1120_with_fixed_price.sql:123-129`、`:305-311`；`20251120_update_recalculate_functions_support_fixed_price.sql:149-156`、`:341-348`
- 机理：`profit` 分支取 `v_loading_weight` 作为乘数，并用 `v_loading_weight > 0` 做隐式分支（等于「有装货重量就按吨加价」）。计车链路的有效数量恒为 1（`20251120_fix_effective_quantity_by_billing_type.sql:51-53`），但此处绕过了有效数量。
- 金额影响：计车链路 `base=1000、profit_rate=50、30 吨` → 应付 2500 而非 1050，单运单单层多付 1450 元；批量重算/改链路会成批放大。该值同时进入 `payable_amount` → 余额扣款（`trigger_deduct_balance_on_cost_insert`）与开票/对账口径。
- 修复建议：四处 `profit` 分支统一改为
  ```sql
  IF v_effective_quantity IS NOT NULL AND v_effective_quantity > 0 THEN
      v_payable_amount := v_base_amount + COALESCE(pp.profit_rate, 0) * v_effective_quantity;
  ELSE
      v_payable_amount := v_base_amount;
  END IF;
  ```
  同步修正注释「基础金额 + (利润 × 装货重量)」。上线前对存量 `calculation_method='profit'` 的运单执行一次受限重算（仅未付款/未开票/未收款 + 非手工行），并出差异清单人工确认。

#### P0-2 编辑运单时 manual 记录被翻转成 auto，金额静默漂移
- 位置：`supabase/migrations/20251202_fix_update_logistics_record_recalc_partner_costs.sql:54`、`:66`、`:106-109`；`src/pages/BusinessEntry/components/LogisticsFormDialog.tsx:812`、`:833`
- 机理：触发器修复（`20251122`）只在「用户未输入金额」时才反推单价；但反推出的 `unit_price` 已落库（>0）。前端编辑回填后把该值原样作为 `p_unit_price` 回传，RPC 以 `p_unit_price > 0` 判定为 auto，于是 `current_cost := ROUND(unit_price × 有效数量, 2)` 覆盖用户原金额，并把 `calculation_mode` 回写成 `auto`。手工保护完全失效（该 RPC 内无 `is_manually_modified` 判断）。
- 金额影响：manual 运单每次编辑都可能被「单价×数量」重算，差额 = 原金额 − 单价×数量（常见几十至数百元/单），且不可追溯（`calculation_mode` 已被改写）。批量编辑时逐单累积。
- 修复建议：RPC 增加显式模式入参（`p_calculation_mode`），或按 `p_current_cost` 是否传入判定 manual；auto 判定改为「传入 unit_price 且显式声明 auto」，并在 UPDATE 时保留 `is_manually_modified` 语义。前端 `:812` 仅在 auto 模式才传 `p_unit_price`。

#### P0-3 开票申请总额取前端值，服务端不复核
- 位置：`supabase/migrations/202612121204_fix_f7_f11_concurrency_locks_and_request_number_retry.sql:560`、`:597`、`:620`、`:649`
- 机理：`total_amount` 直接取 `v_sheet->>'total_invoiceable'`，明细取前端 `payable_amount`；服务端只加锁 + 校验状态，未按 DB 重算。
- 金额影响：前端被篡改或版本不一致时，开票申请金额可高于实际应付（应收虚增），并作为后续收款/对账基准；差额无上限。
- 修复建议：在行锁内 `SELECT COALESCE(SUM(payable_amount),0) FROM logistics_partner_costs WHERE id = ANY(...)` 复核；允许 `abs(diff) <= 0.01`，否则抛错并回传服务端金额。明细金额一律以 DB 行为准，忽略前端传入的 `payable_amount`。

### P1（口径错误 / 可绕过计算 / 幂等缺失）

#### P1-1 汇总按 `level` 判定收付方向，未按 `partner_type`，且未排除「本公司」
- 位置：`20261127_08_chain_profit_report.sql:88-89`（`revenue = level = max_level`，`cost = level < max_level`）、`:348-368`（应收账龄只取最高层）；`20251102_create_financial_overview_data_function.sql:38`、`:53`、`:67`、`:81`、`:97`、`:117`（全部 `ORDER BY level DESC` 取最高层）
- 机理：铁律要求「收付方向靠 `partner_type` 不靠 level」「本公司不计」。当前实现把「最高层」等同于货主、其余层等同于成本；链路一旦把货主配在低层，或链路中含 `partner_type='本公司'` / `'资方'` 的层，收入与成本会错位、内部层会被重复计为成本。重算函数写入成本行时也未过滤 `partner_type`（`20251120_update_all_recalc_functions_to_1120_with_fixed_price.sql:92-103` 直接遍历 `project_partners`）。
- 金额影响：单个含本公司层的链路，成本虚增一整层金额（可能占毛利 20%–50%）；货主层不在最高层时收入与成本整体互换，毛利符号可能反转。
- 修复建议：所有汇总改为 `JOIN partners p ON p.id = lpc.partner_id`，`revenue` 取 `p.partner_type='货主'` 行，`cost` 取 `p.partner_type IN ('合作商','资方')` 行，`partner_type='本公司'` 整行剔除；`level` 仅用于展示顺序。

#### P1-2 前端直接 UPDATE 金额字段并置 `is_manually_modified=true`（绕过服务端算法）
- 位置：`src/components/LogisticsRecordModifyActions.tsx:520-527`（`update logistics_partner_costs set payable_amount, is_manually_modified=true`）、`:533-539`（同步写 `logistics_records.payable_cost`）、`:508-513`（按 `level DESC` 取「最高层」而非按 `partner_type='货主'`）
- 机理：批量改应收完全在前端拼金额后直写表，无 RPC、无服务端校验、无审计；目标行按层级猜测。
- 金额影响：任意金额可入库；若命中非货主层，改的是成本而非应收，毛利口径随之错位。
- 修复建议：改为调用服务端 RPC（带权限校验 + `partner_type='货主'` 定位 + 金额范围校验 + 审计日志）；前端只提交「运单 ID + 新金额 + 原因」。

#### P1-3 货主看板用 `logistics_records.payable_cost` 充当货主金额
- 位置：`20250122_create_shipper_dashboard_functions.sql:84`（`SUM(lr.payable_cost)`）、`:90` 附近同一聚合
- 机理：`payable_cost` 按铁律是「我方应付成本」，不是货主应付我方的应收；货主应收应为该运单货主层 `logistics_partner_costs.payable_amount`。
- 金额影响：看板金额与财务应收系统性偏差（税率差 + 利润差），典型 5%–20%。
- 修复建议：改为关联 `logistics_partner_costs` 且 `partner_type='货主'` 的 `payable_amount` 求和。

#### P1-4 `logistics_partner_costs` 缺少业务唯一约束，幂等全靠函数内守卫
- 位置：`20250116_update_database_schema_comprehensive.sql:772-775`（仅有 4 个普通索引，无 UNIQUE）；全仓库 grep 无 `UNIQUE ... logistics_partner_costs`、无对该表的 `ON CONFLICT`
- 机理：`(logistics_record_id, partner_id, level)` 无唯一约束；幂等依赖 `recalculate_*` 的 `DELETE`（`20251120_update_all...:84`、`:265`；`20251120_update_recalculate...:79`、`:281`）+ `NOT EXISTS` 守卫（`20261127_03:303`）。已有修复各自正确，但任何新写入路径（新增触发器、并发调用、补数据脚本）都可能插重。
- 金额影响：重复行 → 收入/成本翻倍，余额重复扣（P0-c 即由此引发）。
- 修复建议：先去重再建 `CREATE UNIQUE INDEX uk_lpc_record_partner_level ON logistics_partner_costs(logistics_record_id, partner_id, level);`，所有写入改 `INSERT ... ON CONFLICT DO UPDATE`。

#### P1-5 「待开票金额」用付款状态推导，未用发票状态
- 位置：`20251102_create_financial_overview_data_function.sql:78-83`（`WHERE lr.payment_status IS NULL OR lr.payment_status NOT IN ('Unpaid','Processing')`）
- 机理：待开票应以 `invoice_status` 判断，此处用 `payment_status` 取反，语义无关。
- 金额影响：看板「待开票」与实际可开票金额不等，影响资金计划；不直接改账。
- 修复建议：改为 `invoice_status IS NULL OR invoice_status = 'Uninvoiced'`。

### P2（精度 / 一致性 / 可维护性）

#### P2-1 每层 `ROUND(…,2)` 后再汇总，存在可控舍入偏差
- 位置：`20251120_update_all_recalc_functions_to_1120_with_fixed_price.sql:139`、`:321`；`20251120_update_recalculate_functions_support_fixed_price.sql:165`、`:357`；BEFORE 触发器二次舍入 `20251106_standardize_amounts_to_2_decimals.sql:261-272`
- 影响：单运单最多 `0.005 × 层数` 的汇总偏差（5 层 ≤ 0.025 元），按月汇总可忽略；但「重算结果 ≠ 汇总反推」会导致对账差 1 分，人工排查成本高。
- 建议：保留展示层 2 位，汇总用 `SUM` 后统一 `ROUND`（现状已如此），并在对账容差中显式允许 0.01/单。

#### P2-2 含税单价反算提前 `toFixed(2)`，往返不闭合
- 位置：`src/pages/BusinessEntry/components/LogisticsFormDialog.tsx:191-192`（`unitPrice = taxPrice*(1−tax/100)` 后立即 `toFixed(2)`）、`:166-176`（再乘数量 `toFixed(2)`）
- 影响：含税 100、税点 9 → 不含税 91.00 → 反算含税 99.19，单运单 0.81 元级别偏差；与 DB 端 `base/(1−rate)` 口径不一致。
- 建议：单价保留 4 位（`toFixed(4)`）入库，展示层再 2 位；或统一由服务端换算。

#### P2-3 旧付款/回滚函数仍引用 `partner_payment_items`
- 位置：`20250122_add_cancel_payment_function.sql:134`、`20250122_create_payment_cancel_and_rollback_functions.sql:196`
- 影响：若线上该表已删除，任何仍调用这两个旧函数的入口会直接报错（P0-d 同类问题）。当前前端走 `_1126`，但后台脚本/历史 RPC 仍可能命中。表是否存在 `[未验证-需查线上库]`。
- 建议：确认后删除或重写这两个旧函数，避免误用。

#### P2-4 `payable_cost` 注释写成「司机应收」，误导下游口径
- 位置：`20251120_update_all_recalc_functions_to_1120_with_fixed_price.sql:65`（`payable_cost, -- 使用 payable_cost（司机应收）`）；`src/components/SelectiveFieldUpdate.tsx:53` 同义文案
- 影响：直接导致 P1-3 这类「用成本当收入」的实现；后续开发者按注释理解会继续写错。
- 建议：统一注释为「我方应付成本（不参与货主应收计算）」，并修正前端字段说明。

---

## 5. 唯一约束与幂等（第 3 项取证）

- 表定义：`20250116_update_database_schema_comprehensive.sql:229-253`（`base_amount numeric(12,2)`、`payable_amount numeric(12,2)`、`tax_rate numeric(5,4)`）。
- 索引：同文件 `:772-775` —— `idx_..._logistics_record_id`、`_partner_id`、`_invoice_status`、`_payment_status`，**全部非唯一**。
- 全仓库 `grep "UNIQUE.*logistics_partner_costs"` / `"ON CONFLICT"`（针对该表）**无命中**。
- 幂等实现：重算前按 `COALESCE(is_manually_modified,false)=false` 删除旧行再插（`20251120_update_all...:84`、`:265`；`20251120_update_recalculate...:79`、`:281`）；换链路用 `NOT EXISTS` 守卫（`20261127_03:303-309`）；余额回补用 `uk_pbt_reverse_cost`（`20261127_04:118-120`）保证不重复回补。
- 结论：**幂等靠应用层/函数层纪律，不靠数据库约束**，属结构性风险（见 P1-4）。

## 6. 精度与舍入（第 4 项取证）

| 环节 | 实现 | 位置 |
|---|---|---|
| 字段精度 | `base_amount/payable_amount numeric(12,2)`；`tax_rate numeric(5,4)` | `20250116_update_database_schema_comprehensive.sql:229-253` |
| 税率扩容 | `tax_rate → numeric(6,4)` | `20251106_standardize_amounts_to_2_decimals.sql:48`、`:53` |
| 每层计算后舍入 | `v_payable_amount := ROUND(v_payable_amount, 2)` | `20251120_update_all...:139`、`:321`；`..._support_fixed_price.sql:165`、`:357` |
| 落库前触发器再舍入 | `NEW.base_amount/payable_amount := ROUND(...,2)`，`tax_rate := ROUND(...,4)` | `20251106_standardize_amounts_to_2_decimals.sql:261-272` |
| 运单金额舍入 | `round_amounts_to_2_decimals()` BEFORE INSERT/UPDATE on `logistics_records` | 同文件 `:230-256` |
| 前端 | `toFixed(2)` 参与计算链路（先舍入再乘） | `LogisticsFormDialog.tsx:172`、`:192` |

- 浮点混用：前端全程 `parseFloat` + `toFixed`，在「单价×数量」与「含税→不含税」两处提前舍入（P2-2）；DB 端全 `numeric`，无浮点。
- 汇总偏差：每层舍入后 `SUM`，单运单误差上界 `0.005 × 层数`，不构成实质性错账，但对账会出现 1 分差（P2-1）。

## 7. 前端金额参与计算（第 5 项取证）

| 位置 | 行为 | 风险 |
|---|---|---|
| `LogisticsFormDialog.tsx:166-176` | auto 模式 `unitPrice × effectiveQuantity` → `toFixed(2)` → `currentCost` | 前端算完随运单写入（显示与落库同源），与后端 `fixed_price` 公式一致但精度提前舍入 |
| `LogisticsFormDialog.tsx:191-192` | 含税价 × (1−税点/100) → `toFixed(2)` → `unit_price` | 反算不闭合（P2-2） |
| `LogisticsFormDialog.tsx:812`、`:833` | 编辑时把回填 `unitPrice` 作为 `p_unit_price` 传 RPC | 触发 P0-2 模式翻转 |
| `LogisticsRecordModifyActions.tsx:520-527` | **前端直接 UPDATE `payable_amount`** 并置 `is_manually_modified=true` | 完全绕过服务端（P1-2） |
| `LogisticsRecordModifyActions.tsx:533-539` | 同步直写 `logistics_records.payable_cost` | 同上 |
| `LogisticsFormDialog.tsx:197-201` | `currentCost + extraCost` 仅用于展示合计 | 无写库，低风险 |

结论：存在**两条**「前端算完直接写库」的路径（批量改应收直写、编辑运单回传单价触发重算），其余仅展示。

## 8. 汇总口径（第 6 项取证）

| 函数 | 收入定义 | 成本定义 | 是否符合铁律 |
|---|---|---|---|
| `get_chain_profit_report`（`20261127_08_chain_profit_report.sql:36-130`） | `SUM(payable_amount) FILTER (WHERE level = max_level)`（`:88`） | `SUM(payable_amount) FILTER (WHERE level < max_level)`（`:89`），毛利 = 收入 − 成本（`:120`） | **形式符合、实现不合规**：用 `level` 而非 `partner_type`，且未排除本公司层（P1-1） |
| `get_receivable_aging`（同文件 `:326-400`） | 最高层 `payable_amount` 且未付款（`:365-368`） | — | 同上，按 level 不按 partner_type |
| `get_financial_overview_data`（`20251102_create_financial_overview_data_function.sql:15-152`） | 最高层 `payable_amount` 当「总应收/本月应收」（`:38`、`:53`） | 无成本口径 | 部分符合：收入取了货主层金额的近似，但未校验 `partner_type`；「待开票」用付款状态（P1-5） |
| 货主看板（`20250122_create_shipper_dashboard_functions.sql:84-90`） | `SUM(lr.payable_cost)` | — | **不符合**：用我方应付成本当货主金额（P1-3） |

- 本公司不计：全仓库汇总函数均无 `partner_type='本公司'` 排除逻辑（grep `partner_type` 仅出现在付款/层级维护/货主看板），**未落地**。
- 「base_amount 全层共享、不级联」：重算函数一次性把 `logistics_records.payable_cost` 取入 `v_base_amount`（`20251120_update_all...:63-69`），循环内每层都用同一原始值，未用上行 `payable_amount` 做下一层基数，符合铁律。
- 「链路是计价快照，不改旧链路」：`project_partners` 按 `chain_id` 过滤（`20251120_update_all...:100-103`），改链路走 `20261127_03` 的删除重建，符合。
- 「`reconciliation_status` 不参与金额」：金额相关函数未见该字段，符合。

## 9. 未验证项（需查线上库）

1. `partner_payment_items` 表是否仍存在；`uk_pbt_reverse_cost` 与三个余额触发器的实际启用状态（仓库脚本断言在 `202612121800:86-91`，但线上是否执行未知）。
2. 修正脚本（`202612121320`、`202612121800`）执行后 `partners.balance` 是否与 `partner_balance_transactions` 对齐。
3. 是否存在 `calculation_method='profit'` 且 `billing_type_id=2` 的存量运单，以及其已生成 `payable_amount` 的偏差总额（需线上 SQL 统计）。
4. 线上是否仍存在仅 `_1114/_1116` 的旧函数副本（与 `_1120` 并存但前端已切新版）。

---

*审计官：fin-auditor ｜ 只读审计，未执行任何写操作。*
