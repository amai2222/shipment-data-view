-- ============================================================================
-- F13：角色模板权限键补种
-- 现状：role_permission_templates 里没有任何角色模板包含 finance.approve_invoice、
--       finance.rollback_invoice_approval，非管理员的财务无法批量审批开票申请、
--       无法批量取消开票审批（has_function_permission 对 admin 直接放行，所以管理员不受影响）。
-- 做法（只做这两项，不加别的键）：
--   已拥有 finance.approve_payment 的角色模板          -> 追加 finance.approve_invoice
--   已拥有 finance.rollback_payment_approval 的角色模板 -> 追加 finance.rollback_invoice_approval
--   已存在则跳过。
-- 追加（team-lead 决定）：finance 角色模板没有 finance.rollback_payment_approval，但改动前财务可以通过
--   直接改表取消开票审批，为保持能力不变，单独给 finance 角色模板追加 finance.rollback_invoice_approval。
-- 修改前快照与回滚语句：ubantu ~/zkzy-backups/fn-before-20261212/f12-17-before/role_permission_templates_*
-- ============================================================================
BEGIN;

UPDATE public.role_permission_templates
SET function_permissions = array_append(function_permissions, 'finance.approve_invoice')
WHERE 'finance.approve_payment' = ANY(function_permissions)
  AND NOT ('finance.approve_invoice' = ANY(function_permissions));

UPDATE public.role_permission_templates
SET function_permissions = array_append(function_permissions, 'finance.rollback_invoice_approval')
WHERE 'finance.rollback_payment_approval' = ANY(function_permissions)
  AND NOT ('finance.rollback_invoice_approval' = ANY(function_permissions));

UPDATE public.role_permission_templates
SET function_permissions = array_append(function_permissions, 'finance.rollback_invoice_approval')
WHERE role = 'finance'::app_role
  AND NOT ('finance.rollback_invoice_approval' = ANY(function_permissions));

COMMIT;
