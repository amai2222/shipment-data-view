import { describe, it, expect, vi, beforeEach } from 'vitest';
import * as api from './paymentInvoiceApi';
import type { RpcCapableClient } from './paymentInvoiceApi';

/**
 * 用 mock 客户端验证数据访问层：
 *  - 每个导出函数调用的数据库函数名正确
 *  - 参数原样透传（同一个对象，不克隆、不改键名）
 *  - { data, error } 原样返回
 */

function makeMock(data: unknown = null, error: unknown = null) {
  const rpc = vi.fn().mockResolvedValue({ data, error });
  const invoke = vi.fn().mockResolvedValue({ data, error });
  const client: RpcCapableClient = { rpc, functions: { invoke } };
  return { client, rpc, invoke };
}

/** 带参数的 RPC 包装函数 */
const RPC_WITH_ARGS = {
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
} as const;

type RpcFn = (c: RpcCapableClient, a: Record<string, unknown>) => Promise<unknown>;
const fnMap = api as unknown as Record<string, RpcFn>;

beforeEach(() => {
  vi.clearAllMocks();
});

describe('RPC 包装函数：函数名与参数透传', () => {
  for (const [jsName, dbName] of Object.entries(RPC_WITH_ARGS)) {
    it(`${jsName} -> rpc('${dbName}')`, async () => {
      const payload = { p_record_ids: ['a', 'b'], p_chain_name: '默认链路', p_amount: 12.5 };
      const { client, rpc } = makeMock({ ok: true }, null);
      const res = await fnMap[jsName](client, payload);

      expect(rpc).toHaveBeenCalledTimes(1);
      expect(rpc.mock.calls[0][0]).toBe(dbName);
      expect(rpc.mock.calls[0][1]).toBe(payload); // 同一引用，未克隆
      expect(res).toEqual({ data: { ok: true }, error: null });
    });
  }

  it('getAllUsedPlatforms 不带参数调用', async () => {
    const rows = [{ platform_name: '本平台', usage_count: 3 }];
    const { client, rpc } = makeMock(rows, null);
    const res = await api.getAllUsedPlatforms(client);
    expect(rpc).toHaveBeenCalledTimes(1);
    expect(rpc.mock.calls[0][0]).toBe('get_all_used_platforms');
    expect(rpc.mock.calls[0][1]).toBeUndefined();
    expect(res.data).toEqual(rows);
    expect(res.error).toBeNull();
  });
});

describe('RPC 名称表与包装函数一一对应', () => {
  it('每个数据库函数名都有包装函数，且无重复', async () => {
    const allNames = new Set<string>(Object.values(api.PAYMENT_INVOICE_RPC));
    const called = new Set<string>();
    const { client, rpc } = makeMock(null, null);
    rpc.mockImplementation(async (name: string) => {
      called.add(name);
      return { data: null, error: null };
    });

    for (const jsName of Object.keys(RPC_WITH_ARGS)) await fnMap[jsName](client, {});
    await api.getAllUsedPlatforms(client);

    expect([...called].sort()).toEqual([...allNames].sort());
    expect(allNames.size).toBe(Object.values(api.PAYMENT_INVOICE_RPC).length);
  });

  it('数据库函数名只含小写字母、数字、下划线', () => {
    for (const name of Object.values(api.PAYMENT_INVOICE_RPC)) {
      expect(name).toMatch(/^[a-z0-9_]+$/);
    }
  });
});

describe('错误与空值处理', () => {
  it('RPC 返回 error 时原样抛给页面，data 为 null', async () => {
    const dbError = { message: 'permission denied', code: '42501' };
    const { client } = makeMock(null, dbError);
    const res = await api.batchPayPaymentRequests(client, { p_request_ids: ['x'] });
    expect(res).toEqual({ data: null, error: dbError });
  });

  it('RPC 返回 data 为 undefined 时归一为 null', async () => {
    const { client } = makeMock(undefined, null);
    const res = await api.voidInvoiceRequest(client, { p_request_number: 'N1' });
    expect(res.data).toBeNull();
  });

  it('客户端抛异常时向上冒泡（不吞错）', async () => {
    const client: RpcCapableClient = {
      rpc: vi.fn().mockRejectedValue(new Error('network down')),
      functions: { invoke: vi.fn() },
    };
    await expect(api.cancelPaymentRequest(client, {})).rejects.toThrow('network down');
  });
});

describe('Edge Function', () => {
  it('exportPaymentExcel 调 export-excel，body 为 { requestId }', async () => {
    const { client, invoke } = makeMock({ signedUrl: 'https://example.invalid/x.xlsx' }, null);
    const res = await api.exportPaymentExcel(client, { requestId: 'R-001' });
    expect(invoke).toHaveBeenCalledTimes(1);
    expect(invoke.mock.calls[0][0]).toBe('export-excel');
    expect(invoke.mock.calls[0][1]).toEqual({ body: { requestId: 'R-001' } });
    expect(res.data).toEqual({ signedUrl: 'https://example.invalid/x.xlsx' });
  });

  it('uploadToQiniu 调 qiniu-upload，body 原样透传', async () => {
    const body = {
      files: [{ name: 'a.jpg' }],
      namingParams: { projectName: 'InvoiceReceipt', customName: '收款回单-N1-1' },
    };
    const { client, invoke } = makeMock({ success: true, urls: ['u1'] }, null);
    const res = await api.uploadToQiniu(client, body);
    expect(invoke.mock.calls[0][0]).toBe('qiniu-upload');
    expect(invoke.mock.calls[0][1]).toEqual({ body });
    expect(res.data?.success).toBe(true);
  });

  it('Edge Function 错误对象原样返回（含 context.responseText 的调用方依赖）', async () => {
    const err = { message: 'Edge Function returned a non-2xx status code', context: { responseText: '{"error":"bad"}' } };
    const { client } = makeMock(null, err);
    const res = await api.exportPaymentExcel(client, { requestId: 'R' });
    expect(res.error).toBe(err);
  });
});
