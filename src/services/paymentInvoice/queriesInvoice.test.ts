import { describe, it, expect, vi, beforeEach } from 'vitest';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import * as queries from './queriesInvoice';
import type { DbCapableClient, QueryChain } from './queryClient';

/**
 * 用 mock 的 from() 链验证表查询封装：
 *  - 表名、select 列、where 条件、排序、single 与两个页面原来的写法逐字一致
 *  - update 的字段键和值不变
 *  - { data, error } 原样返回
 */

interface Call {
  method: string;
  args: unknown[];
}

const CHAIN_METHODS = ['select', 'insert', 'update', 'delete', 'eq', 'neq', 'in', 'order', 'limit', 'single', 'maybeSingle'] as const;

/** 记录链上每个方法调用的 mock 客户端；每个方法都返回同一条链 */
function makeMock(data: unknown = null, error: unknown = null) {
  const tables: string[] = [];
  const calls: Call[] = [];
  const result = Promise.resolve({ data, error });
  const chain = { then: result.then.bind(result) } as QueryChain;
  for (const method of CHAIN_METHODS) {
    Object.assign(chain, {
      [method]: (...args: unknown[]) => {
        calls.push({ method, args });
        return chain;
      },
    });
  }
  const from = vi.fn((table: string) => {
    tables.push(table);
    return chain;
  });
  const client: DbCapableClient = { from };
  return { client, from, tables, calls };
}

const RECORD_IDS = ['REC-1', 'REC-2'];
const STATUSES = ['Pending', 'Approved'];

const PRINT_FORM_COLUMNS = 'id, auto_number, project_id, driver_id, loading_location, unloading_location, loading_date, loading_weight';
const DETAIL_MODAL_COLUMNS = 'id, auto_number, driver_name, license_plate, loading_location, unloading_location, loading_date, loading_weight, payable_cost';

interface Case {
  name: keyof typeof queries;
  run: (c: DbCapableClient) => Promise<unknown>;
  table: string;
  calls: Call[];
}

/** 每个导出函数一条：表名 + 链上的方法与参数（即原页面 supabase.from(...) 的逐字对照） */
const CASES: Case[] = [
  // ---- 项目 ----
  {
    name: 'listProjectsOrderedByName',
    run: (c) => queries.listProjectsOrderedByName(c),
    table: 'projects',
    calls: [{ method: 'select', args: ['id, name'] }, { method: 'order', args: ['name', { ascending: true }] }],
  },
  {
    name: 'listProjects',
    run: (c) => queries.listProjects(c),
    table: 'projects',
    calls: [{ method: 'select', args: ['id, name'] }],
  },
  {
    name: 'getProjectById',
    run: (c) => queries.getProjectById(c, 'PROJ-1'),
    table: 'projects',
    calls: [{ method: 'select', args: ['id, name'] }, { method: 'eq', args: ['id', 'PROJ-1'] }, { method: 'single', args: [] }],
  },
  {
    name: 'getProjectNameById',
    run: (c) => queries.getProjectNameById(c, 'PROJ-1'),
    table: 'projects',
    calls: [{ method: 'select', args: ['name'] }, { method: 'eq', args: ['id', 'PROJ-1'] }, { method: 'single', args: [] }],
  },

  // ---- 司机 ----
  {
    name: 'listDrivers',
    run: (c) => queries.listDrivers(c),
    table: 'drivers',
    calls: [{ method: 'select', args: ['id, name'] }],
  },
  {
    name: 'listDriversWithPlate',
    run: (c) => queries.listDriversWithPlate(c),
    table: 'drivers',
    calls: [{ method: 'select', args: ['id, name, license_plate'] }],
  },
  {
    name: 'getDriverContactById',
    run: (c) => queries.getDriverContactById(c, 'DRV-1'),
    table: 'drivers',
    calls: [{ method: 'select', args: ['id, name, license_plate, phone'] }, { method: 'eq', args: ['id', 'DRV-1'] }, { method: 'single', args: [] }],
  },

  // ---- 合作链路名称 ----
  {
    name: 'getPartnerChainNameById',
    run: (c) => queries.getPartnerChainNameById(c, 'CHAIN-1'),
    table: 'partner_chains',
    calls: [{ method: 'select', args: ['chain_name'] }, { method: 'eq', args: ['id', 'CHAIN-1'] }, { method: 'single', args: [] }],
  },

  // ---- 开票申请单 ----
  {
    name: 'listInvoiceRequestIdsByStatus',
    run: (c) => queries.listInvoiceRequestIdsByStatus(c, STATUSES),
    table: 'invoice_requests',
    calls: [{ method: 'select', args: ['id'] }, { method: 'in', args: ['status', STATUSES] }],
  },
  {
    name: 'updateInvoiceRequestStatusToPending',
    run: (c) => queries.updateInvoiceRequestStatusToPending(c, 'INV-001'),
    table: 'invoice_requests',
    calls: [{ method: 'update', args: [{ status: 'Pending' }] }, { method: 'eq', args: ['request_number', 'INV-001'] }],
  },
  {
    name: 'listInvoiceRequestDetails',
    run: (c) => queries.listInvoiceRequestDetails(c, 'REQ-1'),
    table: 'invoice_request_details',
    calls: [{ method: 'select', args: ['*'] }, { method: 'eq', args: ['invoice_request_id', 'REQ-1'] }],
  },

  // ---- 合作方开票信息 ----
  {
    name: 'getPartnerBankTaxInfo',
    run: (c) => queries.getPartnerBankTaxInfo(c, 'PARTNER-1'),
    table: 'partner_bank_details',
    calls: [{ method: 'select', args: ['tax_number, full_name'] }, { method: 'eq', args: ['partner_id', 'PARTNER-1'] }, { method: 'single', args: [] }],
  },

  // ---- 运单 ----
  {
    name: 'getLogisticsRecordById',
    run: (c) => queries.getLogisticsRecordById(c, 'REC-1'),
    table: 'logistics_records',
    calls: [{ method: 'select', args: ['*'] }, { method: 'eq', args: ['id', 'REC-1'] }, { method: 'single', args: [] }],
  },
  {
    name: 'listLogisticsRecordsForPrintForm',
    run: (c) => queries.listLogisticsRecordsForPrintForm(c, RECORD_IDS),
    table: 'logistics_records',
    calls: [{ method: 'select', args: [PRINT_FORM_COLUMNS] }, { method: 'in', args: ['id', RECORD_IDS] }],
  },
  {
    name: 'listLogisticsRecordsForPrintFormWithPlate',
    run: (c) => queries.listLogisticsRecordsForPrintFormWithPlate(c, RECORD_IDS),
    table: 'logistics_records',
    calls: [{ method: 'select', args: ['id, auto_number, project_id, driver_id, license_plate, loading_location, unloading_location, loading_date, loading_weight'] }, { method: 'in', args: ['id', RECORD_IDS] }],
  },
  {
    name: 'listLogisticsRecordsForDetailModal',
    run: (c) => queries.listLogisticsRecordsForDetailModal(c, RECORD_IDS),
    table: 'logistics_records',
    calls: [{ method: 'select', args: [DETAIL_MODAL_COLUMNS] }, { method: 'in', args: ['id', RECORD_IDS] }],
  },
  {
    name: 'listLogisticsRecordsForDetailModalWithTrackings',
    run: (c) => queries.listLogisticsRecordsForDetailModalWithTrackings(c, RECORD_IDS),
    table: 'logistics_records',
    calls: [{ method: 'select', args: [`${DETAIL_MODAL_COLUMNS}, external_tracking_numbers, other_platform_names`] }, { method: 'in', args: ['id', RECORD_IDS] }],
  },
];

beforeEach(() => {
  vi.clearAllMocks();
});

describe('每个查询函数：表名、列、条件、排序、single 与页面原写法一致', () => {
  for (const c of CASES) {
    it(`${c.name} -> from('${c.table}')`, async () => {
      const rows = [{ id: 'row-1' }];
      const { client, from, tables, calls } = makeMock(rows, null);
      const res = await c.run(client);

      expect(from).toHaveBeenCalledTimes(1);
      expect(tables).toEqual([c.table]);
      expect(calls).toEqual(c.calls);
      expect(res).toEqual({ data: rows, error: null });
    });
  }

  it('每个导出函数都有用例（新增函数必须同步补用例）', () => {
    expect(Object.keys(queries).sort()).toEqual(CASES.map((c) => c.name).sort());
  });
});

describe('返回值：data / error 原样返回', () => {
  it('列表查询：数组引用原样返回', async () => {
    const rows = [{ id: 'P-1', name: '项目一' }, { id: 'P-2', name: '项目二' }];
    const { client } = makeMock(rows, null);
    const res = await queries.listProjectsOrderedByName(client);
    expect(res.data).toBe(rows);
    expect(res.error).toBeNull();
  });

  it('single 查询：对象原样返回', async () => {
    const row = { tax_number: '91530000MA000000XX', full_name: '某某供应链有限公司' };
    const { client } = makeMock(row, null);
    const res = await queries.getPartnerBankTaxInfo(client, 'PARTNER-1');
    expect(res).toEqual({ data: row, error: null });
  });

  it('运单整行：其他平台运单号的多种形态不被改写', async () => {
    const row = {
      id: 'REC-1',
      external_tracking_numbers: ['A-1|A-2', ['B-1'], { platform: '中科智运', trackingNumbers: ['C-1'] }],
      other_platform_names: ['中科智运'],
    };
    const { client } = makeMock(row, null);
    const res = await queries.getLogisticsRecordById(client, 'REC-1');
    expect(res.data).toBe(row);
  });

  it('update 不带 select：data 为 null', async () => {
    const { client } = makeMock(null, null);
    const res = await queries.updateInvoiceRequestStatusToPending(client, 'INV-001');
    expect(res).toEqual({ data: null, error: null });
  });

  it('数据库返回 error 时对象原样返回（同一引用），data 为 null', async () => {
    const dbError = { message: 'permission denied', code: '42501' };
    const { client } = makeMock(null, dbError);
    const res = await queries.listInvoiceRequestDetails(client, 'REQ-1');
    expect(res.error).toBe(dbError);
    expect(res.data).toBeNull();
  });

  it('客户端返回的 data 为 undefined 时归一为 null', async () => {
    const { client } = makeMock(undefined, null);
    const res = await queries.getLogisticsRecordById(client, 'REC-1');
    expect(res.data).toBeNull();
  });

  it('客户端抛异常时向上冒泡（不吞错）', async () => {
    const client: DbCapableClient = {
      from: () => {
        const rejected = Promise.reject(new Error('network down'));
        const chain: Record<string, unknown> = { then: rejected.then.bind(rejected) };
        for (const method of CHAIN_METHODS) chain[method] = () => chain;
        return chain as unknown as QueryChain;
      },
    };
    await expect(queries.listProjects(client)).rejects.toThrow('network down');
  });
});

describe('参数透传', () => {
  it('in 的 ID 数组是同一个引用，不克隆、不改顺序', async () => {
    const { client, calls } = makeMock([], null);
    await queries.listLogisticsRecordsForDetailModal(client, RECORD_IDS);
    expect(calls[1]).toEqual({ method: 'in', args: ['id', RECORD_IDS] });
    expect(calls[1].args[1]).toBe(RECORD_IDS);
  });

  it('状态列表原样透传给 in', async () => {
    const { client, calls } = makeMock([], null);
    await queries.listInvoiceRequestIdsByStatus(client, STATUSES);
    expect(calls[1].args[1]).toBe(STATUSES);
  });

  it('update 只写 status 一个字段，值固定为 Pending', async () => {
    const { client, calls } = makeMock(null, null);
    await queries.updateInvoiceRequestStatusToPending(client, 'INV-001');
    expect(calls[0].method).toBe('update');
    expect(calls[0].args[0]).toEqual({ status: 'Pending' });
    expect(Object.keys(calls[0].args[0] as object)).toEqual(['status']);
    // 原页面没有 .select()，封装后也不能带
    expect(calls.some((x) => x.method === 'select' || x.method === 'single')).toBe(false);
  });
});

describe('页面不再直接查表', () => {
  it('PaymentInvoice / InvoiceAudit 中没有 supabase.from(...)', () => {
    for (const page of ['PaymentInvoice.tsx', 'InvoiceAudit.tsx']) {
      // 只查表查询：Array.from(...) 不算
      const source = readFileSync(path.resolve(__dirname, '../../pages', page), 'utf8');
      expect(source).not.toMatch(/\.from\('/);
    }
  });
});
