/**
 * 支付 / 发票模块 — 数据访问层（RPC + Edge Function）
 *
 * 页面（PaymentInvoice / PaymentRequest / PaymentAudit / InvoiceAudit 等）
 * 不再直接写 supabase.rpc('xxx', ...)，统一经由这里的命名函数调用。
 *
 * 约定：
 *  - client 由调用方传入（页面用各自的 supabase / relaxedSupabase），
 *    便于单元测试注入 mock，且不改变原有鉴权客户端。
 *  - 返回值保持 Supabase 的 { data, error } 形状，页面里的错误处理逻辑不用改。
 *  - 函数名映射集中维护，数据库函数改名时只改这里一处。
 */

/** 页面里实际用到的最小客户端能力 */
export interface RpcCapableClient {
  rpc: (fn: string, args?: Record<string, unknown>) => PromiseLike<{ data: unknown; error: unknown }>;  functions: {
    invoke: (fn: string, args?: unknown) => PromiseLike<{ data: unknown; error: unknown }>;
  };
}

/** RPC / Edge Function 返回的错误的公共形状（PostgrestError 与 FunctionsHttpError 的并集） */
export interface RpcError {
  message: string;
  code?: string;
  details?: string;
  hint?: string;
  context?: Response & { responseText?: string };
}

export interface RpcResult<T> {
  data: T | null;
  error: RpcError | null;
}

/** 数据库函数名（唯一真源，修改数据库函数名时同步改这里） */
export const PAYMENT_INVOICE_RPC = {
  // ---- 支付 ----
  getPaymentRequestsFiltered: 'get_payment_requests_filtered_1120',
  getPaymentRequestData: 'get_payment_request_data_1122',
  getPaymentRequestDataV2: 'get_payment_request_data_v2_1124',
  getFilteredUnpaidIds: 'get_filtered_unpaid_ids_1122',
  processPaymentApplication: 'process_payment_application_1126',
  modifyRecordChainWithRecalc: 'modify_logistics_record_chain_with_recalc_1126',
  batchModifyChain: 'batch_modify_chain_1126',
  batchApprovePaymentRequests: 'batch_approve_payment_requests_1126',
  batchPayPaymentRequests: 'batch_pay_payment_requests_1126',
  batchRollbackPaymentApproval: 'batch_rollback_payment_approval_1126',
  rollbackPaymentRequestApproval: 'rollback_payment_request_approval_1126',
  approvePaymentRequest: 'approve_payment_request',
  payPaymentRequest: 'pay_payment_request_1126',
  cancelPaymentRequest: 'cancel_payment_request_1126',
  voidPaymentForRequest: 'void_payment_for_request_1126',
  voidAndDeletePaymentRequests: 'void_and_delete_payment_requests_1126',
  mergePaymentRequests: 'merge_payment_requests',
  unmergePaymentRequest: 'unmerge_payment_request',
  // ---- 发票 ----
  getInvoiceRequestsFiltered: 'get_invoice_requests_filtered_1120',
  batchApproveInvoiceRequests: 'batch_approve_invoice_requests_1126',
  batchRollbackInvoiceApproval: 'batch_rollback_invoice_approval_1126',
  approveInvoiceRequest: 'approve_invoice_request_v2_1126',
  updateInvoiceRequestStatus: 'update_invoice_request_status_1126',
  voidInvoiceRequest: 'void_invoice_request_1126',
  voidAndDeleteInvoiceRequests: 'void_and_delete_invoice_requests_1126',
  mergeInvoiceRequests: 'merge_invoice_requests',
  unmergeInvoiceRequest: 'unmerge_invoice_request',
  receiveInvoicePayment: 'receive_invoice_payment_1120',
  refundInvoiceReceipt: 'refund_invoice_receipt_1120',
  reconcileInvoiceReceipt: 'reconcile_invoice_receipt_1120',
  getReceiptRecords: 'get_receipt_records_1120',
  // ---- 公共 ----
  getAllUsedPlatforms: 'get_all_used_platforms',
} as const;

export type PaymentInvoiceRpcName = (typeof PAYMENT_INVOICE_RPC)[keyof typeof PAYMENT_INVOICE_RPC];

/** Edge Function 名 */
export const PAYMENT_INVOICE_EDGE_FN = {
  exportExcel: 'export-excel',
  qiniuUpload: 'qiniu-upload',
} as const;

/**
 * 通用 RPC 调用。
 * T 默认 any：这几个页面原本使用 relaxedSupabase（any），返回值结构在页面内自行断言；
 * 需要强类型的调用点显式传入 T。
 */
// eslint-disable-next-line @typescript-eslint/no-explicit-any -- 遗留页面依赖宽松返回类型，后续逐个函数收紧
export async function callRpc<T = any>(
  client: RpcCapableClient,
  fn: PaymentInvoiceRpcName,
  args?: Record<string, unknown>,
): Promise<RpcResult<T>> {
  const { data, error } = await client.rpc(fn, args);
  return { data: (data ?? null) as T | null, error: (error ?? null) as RpcError | null };
}

// eslint-disable-next-line @typescript-eslint/no-explicit-any -- 遗留页面依赖宽松返回类型，后续逐个函数收紧
async function callEdge<T = any>(
  client: RpcCapableClient,
  fn: string,
  args?: unknown,
): Promise<RpcResult<T>> {
  const { data, error } = await client.functions.invoke(fn, args);
  return { data: (data ?? null) as T | null, error: (error ?? null) as RpcError | null };
}

// ---------------------------------------------------------------------------
// 公共
// ---------------------------------------------------------------------------

/** 全部使用过的平台名及使用次数 */
export const getAllUsedPlatforms = (client: RpcCapableClient) =>
  callRpc<{ platform_name: string; usage_count: number }[]>(client, PAYMENT_INVOICE_RPC.getAllUsedPlatforms);

// ---------------------------------------------------------------------------
// 支付 — 查询
// ---------------------------------------------------------------------------

export const getPaymentRequestsFiltered = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.getPaymentRequestsFiltered, args);

export const getPaymentRequestData = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.getPaymentRequestData, args);

export const getPaymentRequestDataV2 = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.getPaymentRequestDataV2, args);

/**
 * 跨页全选：按筛选条件取全部“未支付”运单 id，返回 uuid 数组。
 * 后端实测（2026-12-11）的传参要求：
 *  - 只能传函数签名里的 9 个参数，多传签名外的参数（如 p_payment_status_array）会返回 404 PGRST202。
 *  - 参数需要带类型：p_start_date / p_end_date 在后端是 date，传 '' 会报 22007，无值时传 null；p_partner_id 是 uuid，无值时传 null。
 *  - p_project_id 是 text，支持逗号分隔的多个项目 id。
 */
export const getFilteredUnpaidIds = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.getFilteredUnpaidIds, args);

// ---------------------------------------------------------------------------
// 支付 — 申请 / 修改
// ---------------------------------------------------------------------------

export const processPaymentApplication = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.processPaymentApplication, args);

export const modifyRecordChainWithRecalc = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.modifyRecordChainWithRecalc, args);

export const batchModifyChain = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.batchModifyChain, args);

// ---------------------------------------------------------------------------
// 支付 — 审核 / 付款 / 回滚 / 作废 / 合并
// ---------------------------------------------------------------------------

export const batchApprovePaymentRequests = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.batchApprovePaymentRequests, args);

export const batchPayPaymentRequests = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.batchPayPaymentRequests, args);

export const batchRollbackPaymentApproval = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.batchRollbackPaymentApproval, args);

export const rollbackPaymentRequestApproval = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.rollbackPaymentRequestApproval, args);

export const approvePaymentRequest = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.approvePaymentRequest, args);

export const payPaymentRequest = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.payPaymentRequest, args);

export const cancelPaymentRequest = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.cancelPaymentRequest, args);

export const voidPaymentForRequest = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.voidPaymentForRequest, args);

export const voidAndDeletePaymentRequests = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.voidAndDeletePaymentRequests, args);

export const mergePaymentRequests = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.mergePaymentRequests, args);

export const unmergePaymentRequest = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.unmergePaymentRequest, args);

// ---------------------------------------------------------------------------
// 发票
// ---------------------------------------------------------------------------

export const getInvoiceRequestsFiltered = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.getInvoiceRequestsFiltered, args);

export const batchApproveInvoiceRequests = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.batchApproveInvoiceRequests, args);

export const batchRollbackInvoiceApproval = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.batchRollbackInvoiceApproval, args);

export const approveInvoiceRequest = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.approveInvoiceRequest, args);

/**
 * 更新开票申请单的状态 / 备注。线上 invoice_requests 表不开放直接 UPDATE，
 * 状态和权限校验都在后端函数里做；返回 { success, message }，success 为 false 时用 message 提示失败。
 * 参数：p_request_id（申请单 id）、p_status（只改备注时传申请单当前状态）、p_remarks（备注为空时传 null）。
 */
export const updateInvoiceRequestStatus = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc<{ success: boolean; message?: string }>(client, PAYMENT_INVOICE_RPC.updateInvoiceRequestStatus, args);

export const voidInvoiceRequest = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.voidInvoiceRequest, args);

export const voidAndDeleteInvoiceRequests = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.voidAndDeleteInvoiceRequests, args);

export const mergeInvoiceRequests = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.mergeInvoiceRequests, args);

export const unmergeInvoiceRequest = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.unmergeInvoiceRequest, args);

export const receiveInvoicePayment = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.receiveInvoicePayment, args);

export const refundInvoiceReceipt = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.refundInvoiceReceipt, args);

export const reconcileInvoiceReceipt = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.reconcileInvoiceReceipt, args);

export const getReceiptRecords = (client: RpcCapableClient, args: Record<string, unknown>) =>
  callRpc(client, PAYMENT_INVOICE_RPC.getReceiptRecords, args);

// ---------------------------------------------------------------------------
// Edge Function
// ---------------------------------------------------------------------------

/** 导出付款申请 Excel（返回签名下载地址 { signedUrl }） */
export const exportPaymentExcel = (client: RpcCapableClient, body: { requestId: string }) =>
  callEdge<{ signedUrl?: string }>(client, PAYMENT_INVOICE_EDGE_FN.exportExcel, { body });

/** 七牛上传（发票回单附件），返回 { success, error?, urls? } */
export const uploadToQiniu = (client: RpcCapableClient, body: { files: unknown; namingParams: { projectName: string; customName: string } }) =>
  callEdge<{ success: boolean; error?: string; urls?: string[] }>(client, PAYMENT_INVOICE_EDGE_FN.qiniuUpload, { body });
