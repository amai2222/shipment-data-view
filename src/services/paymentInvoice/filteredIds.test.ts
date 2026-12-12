import { describe, it, expect, vi, beforeEach } from 'vitest';
import {
  collectFilteredPaymentRequestIds,
  collectFilteredInvoiceRequestIds,
} from './filteredIds';

import type { RpcCapableClient } from '@/services/paymentInvoiceApi';
const rpc = vi.fn();
const client = { rpc } as unknown as RpcCapableClient;

function rows(from: number, to: number, status = 'Approved') {
  return Array.from({ length: to - from + 1 }, (_, i) => ({
    id: `id-${from + i}`,
    request_id: `req-${from + i}`,
    status: from + i === 3 ? 'Paid' : status,
  }));
}

beforeEach(() => {
  vi.clearAllMocks();
});

describe('collectFilteredPaymentRequestIds', () => {
  it('按页取完所有筛选结果，并只保留指定状态', async () => {
    rpc.mockResolvedValueOnce({ data: rows(0, 199), error: null }).mockResolvedValueOnce({ data: rows(200, 249), error: null });

    const result = await collectFilteredPaymentRequestIds(client, { p_status: 'Approved', p_project_id: 'p1' }, { statuses: ['Approved'] });

    expect(rpc).toHaveBeenCalledTimes(2);
    expect(rpc.mock.calls[0][0]).toBe('get_payment_requests_filtered_1120');
    expect(rpc.mock.calls[0][1]).toEqual({ p_status: 'Approved', p_project_id: 'p1', p_limit: 200, p_offset: 0 });
    expect(rpc.mock.calls[1][1]).toEqual({ p_status: 'Approved', p_project_id: 'p1', p_limit: 200, p_offset: 200 });
    expect(result.error).toBeNull();
    expect(result.ids).toHaveLength(249);
    expect(result.ids).not.toContain('req-3');
    expect(result.partnerIds).toEqual([]);
  });

  it('筛选参数原样透传，不会被替换成只按状态查', async () => {
    rpc.mockResolvedValue({ data: rows(0, 9), error: null });

    await collectFilteredPaymentRequestIds(client, { p_driver_name: '张三', p_status: null, p_project_id: 'a,b' }, { statuses: ['Paid'] });

    expect(rpc.mock.calls[0][1]).toMatchObject({ p_driver_name: '张三', p_status: null, p_project_id: 'a,b' });
  });

  it('中途某一页出错时返回错误，不返回已取到的 id', async () => {
    const err = { message: 'page 2 failed' };
    rpc.mockResolvedValueOnce({ data: rows(0, 199), error: null }).mockResolvedValueOnce({ data: null, error: err });

    const result = await collectFilteredPaymentRequestIds(client, {}, { statuses: [] });

    expect(result.ids).toEqual([]);
    expect(result.error).toBe(err);
  });

  it('后端返回错误时原样抛出且不返回任何 id', async () => {
    const err = { message: 'boom' };
    rpc.mockResolvedValue({ data: null, error: err });

    const result = await collectFilteredPaymentRequestIds(client, {}, { statuses: ['Approved'] });

    expect(result.ids).toEqual([]);
    expect(result.error).toBe(err);
  });

  it('结果为空数组时返回空列表', async () => {
    rpc.mockResolvedValue({ data: [], error: null });

    const result = await collectFilteredPaymentRequestIds(client, {}, { statuses: ['Approved'] });

    expect(result.ids).toEqual([]);
    expect(result.error).toBeNull();
  });

  it('后端分页异常（始终返回满页）时最多取 500 页后停止', async () => {
    rpc.mockResolvedValue({ data: rows(0, 199), error: null });

    const result = await collectFilteredPaymentRequestIds(client, {}, { statuses: [] });

    expect(rpc).toHaveBeenCalledTimes(500);
    expect(result.ids).toEqual([]);
    expect(String((result.error as Error).message)).toContain('请缩小筛选范围');
  }, 20000);
});

describe('collectFilteredInvoiceRequestIds', () => {
  it('从 records 里取 id，并按页码翻页', async () => {
    rpc
      .mockResolvedValueOnce({ data: { records: rows(0, 199), total_count: 250 }, error: null })
      .mockResolvedValueOnce({ data: { records: rows(200, 249), total_count: 250 }, error: null });

    const result = await collectFilteredInvoiceRequestIds(client, { p_request_number: null }, { statuses: ['Approved', 'Pending'] });

    expect(rpc.mock.calls[0][0]).toBe('get_invoice_requests_filtered_1120');
    expect(rpc.mock.calls[0][1]).toEqual({ p_request_number: null, p_page_number: 1, p_page_size: 200 });
    expect(rpc.mock.calls[1][1]).toEqual({ p_request_number: null, p_page_number: 2, p_page_size: 200 });
    expect(result.ids).toHaveLength(249);
  });

  it('excludeMergedRequests：排除合并单本身（后端遇到合并单会整批中止）', async () => {
    rpc.mockResolvedValueOnce({
      data: { records: [{ id: 'id-1', status: 'Pending' }, { id: 'id-2', status: 'Pending', is_merged_request: true }, { id: 'id-3', status: 'Pending', is_merged_request: false }] },
      error: null,
    });

    const result = await collectFilteredInvoiceRequestIds(client, {}, { statuses: ['Pending', 'Approved'], excludeMergedRequests: true });

    expect(result.ids).toEqual(['id-1', 'id-3']);
  });

  it('不传 excludeMergedRequests 时保留合并单（批量审批、合并等场景不受影响）', async () => {
    rpc.mockResolvedValueOnce({
      data: { records: [{ id: 'id-1', status: 'Pending' }, { id: 'id-2', status: 'Pending', is_merged_request: true }, { id: 'id-3', status: 'Pending', is_merged_request: false }] },
      error: null,
    });

    const result = await collectFilteredInvoiceRequestIds(client, {}, { statuses: ['Pending', 'Approved'] });

    expect(result.ids).toEqual(['id-1', 'id-2', 'id-3']);
  });

  it('records 缺失时按空页处理', async () => {
    rpc.mockResolvedValue({ data: { records: null }, error: null });

    const result = await collectFilteredInvoiceRequestIds(client, {}, { statuses: [] });

    expect(result.ids).toEqual([]);
  });
});

describe('collect 的 key 与 partnerIds', () => {
  it('按指定字段取值（开票申请按申请单号）', async () => {
    rpc.mockResolvedValue({ data: { records: [{ id: 'a1', request_number: 'INV-1', status: 'Pending' }, { id: 'a2', request_number: 'INV-2', status: 'Approved' }] }, error: null });

    const result = await collectFilteredInvoiceRequestIds(client, {}, { statuses: ['Pending'], key: 'request_number' });

    expect(result.ids).toEqual(['INV-1']);
  });

  it('汇总去重后的合作方 id', async () => {
    rpc.mockResolvedValue({ data: { records: [{ id: 'r1', request_number: 'I-1', status: 'Pending', partner_id: 'pt-1' }, { id: 'r2', request_number: 'I-2', status: 'Pending', partner_id: 'pt-1' }, { id: 'r3', request_number: 'I-3', status: 'Pending', partner_id: 'pt-2' }] }, error: null });

    const result = await collectFilteredInvoiceRequestIds(client, {}, { statuses: [] });

    expect(result.partnerIds).toEqual(['pt-1', 'pt-2']);
  });
});
