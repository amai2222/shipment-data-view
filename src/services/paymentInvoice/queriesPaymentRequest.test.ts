import { describe, it, expect, vi, beforeEach, afterEach } from 'vitest';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import * as queries from './queriesPaymentRequest';
import type { DbCapableClient, QueryChain } from './queryClient';

/**
 * 用 mock 的 from() 链验证表查询封装：
 *  - 表名、select 列、where 条件、排序、limit、single 与页面原来的写法逐字一致
 *  - update 的字段键和值不变
 *  - { data, error } 原样返回
 */

interface Call {
  method: string;
  args: unknown[];
}

const CHAIN_METHODS = ['select', 'insert', 'update', 'delete', 'eq', 'neq', 'in', 'order', 'limit', 'single', 'maybeSingle'] as const;

/** 记录链上每个方法调用的 mock 客户端；每个方法都返回同一条链 */
/** rejectError：模拟网络层失败 —— 链上方法照常可调，但等待结果时 reject */
function makeMock(data: unknown = null, error: unknown = null, rejectError?: Error) {
  const tables: string[] = [];
  const calls: Call[] = [];
  const result = Promise.resolve({ data, error });
  const chain = {} as QueryChain;
  Object.assign(chain, {
    then: (onfulfilled?: never, onrejected?: never) =>
      rejectError ? Promise.reject(rejectError).then(onfulfilled, onrejected) : result.then(onfulfilled, onrejected),
  });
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

const KEY = { logisticsRecordId: 'REC-1', partnerId: 'PARTNER-1', level: 2 };

beforeEach(() => {
  vi.useFakeTimers();
  vi.setSystemTime(new Date('2026-12-11T08:00:00.000Z'));
});

afterEach(() => {
  vi.useRealTimers();
});

describe('每个查询函数：表名、列、条件、排序与页面原写法一致', () => {
  const cases: Array<{ name: keyof typeof queries; run: (c: DbCapableClient) => Promise<unknown>; table: string; calls: Call[] }> = [
    {
      name: 'listProjectOptions',
      run: (c) => queries.listProjectOptions(c),
      table: 'projects',
      calls: [{ method: 'select', args: ['id, name'] }, { method: 'order', args: ['name'] }],
    },
    {
      name: 'listProjectPartners',
      run: (c) => queries.listProjectPartners(c),
      table: 'project_partners',
      calls: [{ method: 'select', args: ['partner_id, level, partners!inner(name)'] }],
    },
    {
      name: 'listPartnerChainsByProject',
      run: (c) => queries.listPartnerChainsByProject(c, 'PROJ-1'),
      table: 'partner_chains',
      calls: [
        { method: 'select', args: ['id, chain_name, is_default, project_id'] },
        { method: 'eq', args: ['project_id', 'PROJ-1'] },
        { method: 'order', args: ['is_default', { ascending: false }] },
      ],
    },
    {
      name: 'listPartnerChainsForBatch',
      run: (c) => queries.listPartnerChainsForBatch(c, 'PROJ-1'),
      table: 'partner_chains',
      calls: [
        { method: 'select', args: ['id, chain_name, is_default'] },
        { method: 'eq', args: ['project_id', 'PROJ-1'] },
        { method: 'order', args: ['is_default', { ascending: false }] },
      ],
    },
    {
      name: 'getRecordStatus',
      run: (c) => queries.getRecordStatus(c, 'REC-1'),
      table: 'logistics_records',
      calls: [{ method: 'select', args: ['payment_status, invoice_status'] }, { method: 'eq', args: ['id', 'REC-1'] }, { method: 'single', args: [] }],
    },
    {
      name: 'getRecordStatusWithChain',
      run: (c) => queries.getRecordStatusWithChain(c, 'REC-1'),
      table: 'logistics_records',
      calls: [
        { method: 'select', args: ['payment_status, invoice_status, chain_id'] },
        { method: 'eq', args: ['id', 'REC-1'] },
        { method: 'single', args: [] },
      ],
    },
    {
      name: 'getPartnerChainNameById',
      run: (c) => queries.getPartnerChainNameById(c, 'CHAIN-1'),
      table: 'partner_chains',
      calls: [{ method: 'select', args: ['chain_name'] }, { method: 'eq', args: ['id', 'CHAIN-1'] }, { method: 'single', args: [] }],
    },
    {
      name: 'getTopLevelPartnerCost',
      run: (c) => queries.getTopLevelPartnerCost(c, 'REC-1'),
      table: 'logistics_partner_costs',
      calls: [
        { method: 'select', args: ['partner_id, level'] },
        { method: 'eq', args: ['logistics_record_id', 'REC-1'] },
        { method: 'order', args: ['level', { ascending: false }] },
        { method: 'limit', args: [1] },
      ],
    },
    {
      name: 'getPartnerPayableAmount',
      run: (c) => queries.getPartnerPayableAmount(c, KEY),
      table: 'logistics_partner_costs',
      calls: [
        { method: 'select', args: ['payable_amount'] },
        { method: 'eq', args: ['logistics_record_id', 'REC-1'] },
        { method: 'eq', args: ['partner_id', 'PARTNER-1'] },
        { method: 'eq', args: ['level', 2] },
        { method: 'single', args: [] },
      ],
    },
    {
      name: 'clearPartnerCostManualFlag',
      run: (c) => queries.clearPartnerCostManualFlag(c, KEY),
      table: 'logistics_partner_costs',
      calls: [
        { method: 'update', args: [{ is_manually_modified: false, updated_at: '2026-12-11T08:00:00.000Z' }] },
        { method: 'eq', args: ['logistics_record_id', 'REC-1'] },
        { method: 'eq', args: ['partner_id', 'PARTNER-1'] },
        { method: 'eq', args: ['level', 2] },
      ],
    },
    {
      name: 'updatePartnerPayableAmount',
      run: (c) => queries.updatePartnerPayableAmount(c, KEY, 123.45),
      table: 'logistics_partner_costs',
      calls: [
        { method: 'update', args: [{ payable_amount: 123.45, is_manually_modified: true, updated_at: '2026-12-11T08:00:00.000Z' }] },
        { method: 'eq', args: ['logistics_record_id', 'REC-1'] },
        { method: 'eq', args: ['partner_id', 'PARTNER-1'] },
        { method: 'eq', args: ['level', 2] },
      ],
    },
    {
      name: 'updateRecordPayableCost',
      run: (c) => queries.updateRecordPayableCost(c, 'REC-1', 88),
      table: 'logistics_records',
      calls: [{ method: 'update', args: [{ payable_cost: 88, updated_at: '2026-12-11T08:00:00.000Z' }] }, { method: 'eq', args: ['id', 'REC-1'] }],
    },
  ];

  for (const { name, run, table, calls } of cases) {
    it(`${name} -> from('${table}')`, async () => {
      const data = [{ marker: name }];
      const { client, from, tables, calls: actual } = makeMock(data, null);

      const res = (await run(client)) as { data: unknown; error: unknown };

      expect(from).toHaveBeenCalledTimes(1);
      expect(tables).toEqual([table]);
      expect(actual).toEqual(calls);
      expect(res.data).toBe(data); // 同一引用，原样返回
      expect(res.error).toBeNull();
    });
  }

  it('用例覆盖了全部导出的查询函数', () => {
    const covered = new Set<string>(cases.map((c) => c.name));
    const exported = Object.keys(queries).filter((k) => k !== 'asDbClient');
    expect(exported.filter((k) => !covered.has(k))).toEqual([]);
    expect(covered.size).toBe(cases.length);
  });

  it('asDbClient 原样返回同一个客户端对象（只做类型适配）', () => {
    const strictLikeClient = { from: vi.fn(), rpc: vi.fn() };
    expect(queries.asDbClient(strictLikeClient as never)).toBe(strictLikeClient);
  });
});

describe('错误与空值处理', () => {
  it('表查询返回 error 时原样抛给页面，data 为 null', async () => {
    const dbError = { message: 'JSON object requested, multiple (or no) rows returned', code: '406' };
    const { client } = makeMock(null, dbError);
    const res = await queries.getRecordStatus(client, 'REC-1');
    expect(res).toEqual({ data: null, error: dbError });
  });

  it('返回的 data 为 undefined 时归一为 null', async () => {
    const { client } = makeMock(undefined, null);
    const res = await queries.listProjectOptions(client);
    expect(res.data).toBeNull();
    expect(res.error).toBeNull();
  });

  it('客户端抛异常时向上冒泡（不吞错）', async () => {
    const { client } = makeMock(null, null, new Error('network down'));
    await expect(queries.listProjectOptions(client)).rejects.toThrow('network down');
  });
});

describe('页面不再直接查表', () => {
  it('PaymentRequest.tsx 中没有 supabase.from(\'xxx\') 调用', () => {
    const source = readFileSync(path.resolve(__dirname, '../../pages/PaymentRequest.tsx'), 'utf8');
    expect(source).not.toMatch(/\.from\(\s*['"`]/);
  });
});
