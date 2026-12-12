-- ============================================================================
-- F2：invoice_requests 状态约束补 Voided / Received
-- 依据：void_invoice_request_1126 写 status='Voided'；收款函数写 status='Received'；
--       前端类型（InvoiceAudit.tsx / PaymentInvoice.tsx）同样包含这两个值。
-- 线上原约束：CHECK (status IN ('Pending','Approved','Completed','Rejected','Merged'))
-- ============================================================================
BEGIN;

ALTER TABLE public.invoice_requests DROP CONSTRAINT invoice_requests_status_check;

ALTER TABLE public.invoice_requests
    ADD CONSTRAINT invoice_requests_status_check
    CHECK (status = ANY (ARRAY['Pending'::text, 'Approved'::text, 'Completed'::text, 'Rejected'::text, 'Merged'::text, 'Voided'::text, 'Received'::text]));

COMMIT;
