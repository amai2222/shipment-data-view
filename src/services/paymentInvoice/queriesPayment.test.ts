import { describe, it, expect, vi, beforeEach } from 'vitest';
import { readFileSync } from 'node:fs';
import path from 'node:path';
import * as queries from './queriesPayment';
import type { DbCapableClient, QueryChain } from './queryClient';

/**
 * 用 mock 的 from() 链验证表查询函数：
 *  - 表名、select 列、过滤条件、排序、single 与预期逐字一致
 *  - 链式调用最终只发出一次请求（from 只调用一次）
 *  - { data, error } 原样返回
 */

type Call = { method: string; args: unknown[] };

const CHAIN_METHODS = [
  'select', 'insert', 'update', 'delete', 'eq', 'neq', 'in', 'order', 'limit', 'single', 'maybeSingle',
] as const;

/** 构造记录每次链式调用的 mock 客户端；await 链时返回 { data, error } */
function makeClient(data: unknown = null, error: unknown = null) {
  const calls: Call[] = [];
  const chain = {
    then: <A, R>(
      onfulfilled?: ((value: { data: unknown; error: unknown }) => A | PromiseLike<A>) | null,
      onrejected?: ((reason: unknown) => R | PromiseLike<R>) | null,
    ): PromiseLike<A | R> => Promise.resolve({ data, error }).then(onfulfilled, onrejected),
  } as QueryChain;
  const recordable = chain as unknown as Record<string, unknown>;
  for (const method of CHAIN_METHODS) {
    recordable[method] = (...args: unknown[]): QueryChain => {
      calls.push({ method, args });
      return chain;
    };
  }
  const from = vi.fn((table: string): QueryChain => {
    calls.push({ method: 'from', args: [table] });
    return chain;
  });
  const client: DbCapableClient = { from };
  return { client, from, calls };
}

/** 把调用记录压成可读的字符串，便于整体比对 */
function trace(calls: Call[]): string[] {
  return calls.map(({ method, args }) =>
    `${method}(${args.map((arg) => (typeof arg === 'object' && arg !== null ? JSON.stringify(arg) : String(arg))).join(', ')})`,
  );
}

// 与原页面 select 字符串逐字一致（含缩进与换行）
const PROJECT_PARTNERS_SELECT = `
          project_id,
          partner_id,
          level,
          partner_chains!inner(chain_name)
        `;

beforeEach(() => {
  vi.clearAllMocks();
});

describe('projects', () => {
  it('listProjects：from(projects).select(id, name)，不排序', async () => {
    const rows = [{ id: 'p1', name: '项目一' }];
    const { client, from, calls } = makeClient(rows, null);
    const res = await queries.listProjects(client);

    expect(trace(calls)).toEqual(['from(projects)', 'select(id, name)']);
    expect(from).toHaveBeenCalledTimes(1);
    expect(res).toEqual({ data: rows, error: null });
  });

  it('listProjectsOrderedByName：order 参数原样透传', async () => {
    const rows = [{ id: 'p1', name: '项目一' }];
    const { client, calls } = makeClient(rows, null);
    const res = await queries.listProjectsOrderedByName(client, { ascending: true });

    expect(trace(calls)).toEqual(['from(projects)', 'select(id, name)', 'order(name, {"ascending":true})']);
    expect(res.data).toBe(rows);
    expect(res.error).toBeNull();
  });

  it('listProjectsOrderedByName：不传 order 参数时等价于 .order(name)', async () => {
    const { client, calls } = makeClient([], null);
    await queries.listProjectsOrderedByName(client);
    expect(trace(calls)).toEqual(['from(projects)', 'select(id, name)', 'order(name, undefined)']);
  });

  it('getProjectById：eq(id).single()', async () => {
    const row = { id: 'p1', name: '项目一' };
    const { client, calls } = makeClient(row, null);
    const res = await queries.getProjectById(client, 'p1');

    expect(trace(calls)).toEqual(['from(projects)', 'select(id, name)', 'eq(id, p1)', 'single()']);
    expect(res).toEqual({ data: row, error: null });
  });
});

describe('project_partners / partners', () => {
  it('listProjectPartnersWithChain：嵌入查询 partner_chains!inner(chain_name) 逐字保留', async () => {
    const rows = [{ project_id: 'p1', partner_id: 'pt1', level: 1, partner_chains: { chain_name: '默认链路' } }];
    const { client, calls } = makeClient(rows, null);
    const res = await queries.listProjectPartnersWithChain(client);

    expect(trace(calls)).toEqual(['from(project_partners)', `select(${PROJECT_PARTNERS_SELECT})`]);
    expect(calls[1].args[0]).toBe(PROJECT_PARTNERS_SELECT);
    expect(res).toEqual({ data: rows, error: null });
  });

  it('listPartners：from(partners).select(id, name, full_name)', async () => {
    const rows = [{ id: 'pt1', name: '合作方A', full_name: '合作方A有限公司' }];
    const { client, calls } = makeClient(rows, null);
    const res = await queries.listPartners(client);

    expect(trace(calls)).toEqual(['from(partners)', 'select(id, name, full_name)']);
    expect(res).toEqual({ data: rows, error: null });
  });
});

describe('logistics_records / partner_chains / drivers', () => {
  it('getLogisticsRecordById：select(*).eq(id).single()', async () => {
    const row = { id: 'r1', auto_number: 'YD001', project_id: 'p1' };
    const { client, calls } = makeClient(row, null);
    const res = await queries.getLogisticsRecordById(client, 'r1');

    expect(trace(calls)).toEqual(['from(logistics_records)', 'select(*)', 'eq(id, r1)', 'single()']);
    expect(res).toEqual({ data: row, error: null });
  });

  it('getChainNameById：from(partner_chains).select(chain_name).eq(id).single()', async () => {
    const row = { chain_name: '默认链路' };
    const { client, calls } = makeClient(row, null);
    const res = await queries.getChainNameById(client, 'c1');

    expect(trace(calls)).toEqual(['from(partner_chains)', 'select(chain_name)', 'eq(id, c1)', 'single()']);
    expect(res).toEqual({ data: row, error: null });
  });

  it('getDriverById：from(drivers).select(id, name, license_plate, phone).eq(id).single()', async () => {
    const row = { id: 'd1', name: '张师傅', license_plate: '苏A00001', phone: '13800000000' };
    const { client, calls } = makeClient(row, null);
    const res = await queries.getDriverById(client, 'd1');

    expect(trace(calls)).toEqual(['from(drivers)', 'select(id, name, license_plate, phone)', 'eq(id, d1)', 'single()']);
    expect(res).toEqual({ data: row, error: null });
  });
});

describe('payment_requests', () => {
  it('listPaymentRequestIdsByStatus：select(request_id).eq(status, ...)', async () => {
    const rows = [{ request_id: 'FK-001' }];
    const { client, calls } = makeClient(rows, null);
    const res = await queries.listPaymentRequestIdsByStatus(client, 'Approved');

    expect(trace(calls)).toEqual(['from(payment_requests)', 'select(request_id)', 'eq(status, Approved)']);
    expect(res).toEqual({ data: rows, error: null });
  });

  it('listPaymentRequestIdsByStatuses：select(request_id).in(status, [...])', async () => {
    const statuses = ['Pending', 'Approved'];
    const rows = [{ request_id: 'FK-001' }, { request_id: 'FK-002' }];
    const { client, calls } = makeClient(rows, null);
    const res = await queries.listPaymentRequestIdsByStatuses(client, statuses);

    expect(trace(calls)).toEqual(['from(payment_requests)', 'select(request_id)', 'in(status, ["Pending","Approved"])']);
    expect(calls[2].args[1]).toBe(statuses); // 同一引用，未克隆
    expect(res).toEqual({ data: rows, error: null });
  });

  it('approvePaymentRequestStatus：update({ status: Approved }).eq(id, ...)，不带 select', async () => {
    const { client, calls } = makeClient(null, null);
    const res = await queries.approvePaymentRequestStatus(client, 'row-1');

    expect(trace(calls)).toEqual(['from(payment_requests)', 'update({"status":"Approved"})', 'eq(id, row-1)']);
    expect(calls.some((c) => c.method === 'select')).toBe(false);
    expect(res).toEqual({ data: null, error: null });
  });

  it('resetPaidPaymentRequestsToPending：update(...).in(request_id, ids).eq(status, Paid)', async () => {
    vi.useFakeTimers();
    vi.setSystemTime(new Date('2026-12-11T08:00:00.000Z'));
    try {
      const ids = ['FK-001', 'FK-002'];
      const { client, calls } = makeClient(null, null);
      const res = await queries.resetPaidPaymentRequestsToPending(client, ids);

      expect(trace(calls)).toEqual([
        'from(payment_requests)',
        'update({"status":"Pending","updated_at":"2026-12-11T08:00:00.000Z"})',
        'in(request_id, ["FK-001","FK-002"])',
        'eq(status, Paid)',
      ]);
      expect(calls[2].args[1]).toBe(ids);
      expect(res).toEqual({ data: null, error: null });
    } finally {
      vi.useRealTimers();
    }
  });
});

describe('返回值归一与异常', () => {
  it('error 对象原样返回，data 为 null', async () => {
    const dbError = { message: 'permission denied', code: '42501' };
    const { client } = makeClient(null, dbError);
    const res = await queries.listProjects(client);
    expect(res).toEqual({ data: null, error: dbError });
  });

  it('链返回的 data 为 undefined 时归一为 null', async () => {
    const { client } = makeClient(undefined, undefined);
    const res = await queries.getDriverById(client, 'd1');
    expect(res).toEqual({ data: null, error: null });
  });

  it('链在 await 时抛异常，向上冒泡（不吞错）', async () => {
    const reason = new Error('network down');
    const rejectingChain: QueryChain = {
      // 与真实 thenable 一致：把处理函数转发给一个已拒绝的 Promise
      then: (onFulfilled, onRejected) => Promise.reject(reason).then(onFulfilled, onRejected),
    } as unknown as QueryChain;
    (rejectingChain as unknown as { select: () => QueryChain }).select = () => rejectingChain;
    const client: DbCapableClient = { from: () => rejectingChain };
    await expect(queries.listPartners(client)).rejects.toThrow('network down');
  });
});

describe('页面不再直接查表', () => {
  it('PaymentAudit / PaymentRequestsList 源码中没有 supabase.from(\'...\')', () => {
    for (const page of ['PaymentAudit.tsx', 'PaymentRequestsList.tsx']) {
      const source = readFileSync(path.resolve(__dirname, `../../pages/${page}`), 'utf8');
      expect(source, page).not.toMatch(/\.from\('/);
    }
  });
});
