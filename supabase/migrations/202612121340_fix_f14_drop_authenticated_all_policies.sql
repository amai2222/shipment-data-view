-- ============================================================================
-- F14：收紧 G4 策略 —— 对前端不直接访问、且含敏感数据的表，DROP <表名>_authenticated_all
-- 逐表核对结果（E:\shipment-data-view\src）：
--   以下 9 张表：没有任何 .from('<表名>') 访问（字面量与动态表名都没有），仅 types.ts 里有类型定义 ->
--     invoice_receipt_records 以外的 9 张全部 DROP
--   invoice_receipt_records：src/pages/Settings/SystemBackup.tsx 以动态表名 .from(tableName)
--     （selectedTables 的 key 'invoice_receipt_records'，第 60/113/193 行）直接读写 -> 【保留】策略
-- DROP 后这些表对 authenticated 为默认拒绝（RLS 已开启）；后端经 SECURITY DEFINER 函数访问不受影响。
-- 策略回滚语句：ubantu ~/zkzy-backups/fn-before-20261212/f12-17-before/policies_rollback_f14.sql
-- ============================================================================
BEGIN;

DROP POLICY IF EXISTS internal_driver_monthly_salary_authenticated_all ON public.internal_driver_monthly_salary;
DROP POLICY IF EXISTS internal_vehicle_ledger_authenticated_all ON public.internal_vehicle_ledger;
DROP POLICY IF EXISTS internal_vehicle_monthly_income_authenticated_all ON public.internal_vehicle_monthly_income;
DROP POLICY IF EXISTS internal_vehicle_expense_details_authenticated_all ON public.internal_vehicle_expense_details;
DROP POLICY IF EXISTS internal_vehicle_certificates_authenticated_all ON public.internal_vehicle_certificates;
DROP POLICY IF EXISTS internal_vehicle_driver_history_authenticated_all ON public.internal_vehicle_driver_history;
DROP POLICY IF EXISTS function_backup_log_authenticated_all ON public.function_backup_log;
DROP POLICY IF EXISTS frontend_error_logs_authenticated_all ON public.frontend_error_logs;
DROP POLICY IF EXISTS external_platforms_authenticated_all ON public.external_platforms;

-- 保留：invoice_receipt_records_authenticated_all（SystemBackup.tsx 动态表名直接访问）

COMMIT;
