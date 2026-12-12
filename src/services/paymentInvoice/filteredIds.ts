/**
 * 跨页全选：按页面当前的筛选条件取全部匹配的申请单 id。
 *
 * 页面列表本身是分页的（get_*_filtered 只返回当前页），"选择全部筛选结果"时
 * 必须沿用同一组筛选参数把所有页取完，否则会作用到筛选结果之外的申请单。
 */
import { getInvoiceRequestsFiltered, getPaymentRequestsFiltered } from '@/services/paymentInvoiceApi';
import type { RpcCapableClient } from '@/services/paymentInvoiceApi';

/** 单次分页取多少行；取完为止，所以页大小只影响请求次数 */
export const COLLECT_PAGE_SIZE = 200;

/** 最多取多少页（200 × 500 = 10 万条）；超过说明筛选范围异常，按出错处理而不是悄悄只取一部分 */
export const MAX_COLLECT_PAGES = 500;

export interface FilteredRow {
  id?: string;
  request_id?: string | null;
  request_number?: string | null;
  status?: string | null;
  /** 开票申请：是否为合并单本身（运单已归属它） */
  is_merged_request?: boolean | null;
  partner_id?: string | null;
}

export interface CollectOptions {
  /** 只保留这些状态的申请单；为空表示不按状态过滤 */
  statuses: string[];
  /** 取哪个字段作为返回值：付款申请默认 request_id，开票申请默认 id；批量审批开票申请需要 request_number */
  key?: 'request_id' | 'id' | 'request_number';
  /** 开票申请作废时用：合并单本身不能作废，后端遇到会整批中止，这里提前排除（默认不排除） */
  excludeMergedRequests?: boolean;
}

/** partnerIds：取到的申请单涉及的合作方 id（去重），合并申请时用来校验是否同一合作方 */
export interface CollectResult { ids: string[]; partnerIds: string[]; error: unknown }

export type PageFetcher = (offset: number, limit: number) => Promise<{ rows: FilteredRow[]; error: unknown }>;

async function collect(fetchPage: PageFetcher, options: CollectOptions): Promise<{ ids: string[]; partnerIds: string[]; error: unknown }> {
  const ids = new Set<string>();
  const partnerIds = new Set<string>();

  let offset = 0;
  for (let page = 0; page < MAX_COLLECT_PAGES; page++) {
    const { rows, error } = await fetchPage(offset, COLLECT_PAGE_SIZE);
    if (error) return { ids: [], partnerIds: [], error };
    for (const row of rows) {
      if (options.statuses.length > 0 && !options.statuses.includes(row.status || '')) continue;
      if (options.excludeMergedRequests && row.is_merged_request) continue;
      const id = options.key ? row[options.key] : (row.request_id || row.id);
      if (id) ids.add(id);
      if (row.partner_id) partnerIds.add(row.partner_id);
    }
    offset += rows.length;
    if (rows.length < COLLECT_PAGE_SIZE) return { ids: [...ids], partnerIds: [...partnerIds], error: null };
  }
  return {
    ids: [],
    partnerIds: [],
    error: new Error(`筛选结果超过 ${MAX_COLLECT_PAGES * COLLECT_PAGE_SIZE} 条，请缩小筛选范围后再操作`),
  };
}

/** 付款申请：args 是页面传给 get_payment_requests_filtered 的筛选参数（不含 p_limit / p_offset） */
export async function collectFilteredPaymentRequestIds(
  client: RpcCapableClient,
  args: Record<string, unknown>,
  options: CollectOptions,
): Promise<CollectResult> {
  return collect(
    async (offset, limit) => {
      const { data, error } = await getPaymentRequestsFiltered(client, { ...args, p_limit: limit, p_offset: offset });
      return { rows: (data as FilteredRow[] | null) || [], error };
    },
    options,
  );
}

/** 开票申请：args 是页面传给 get_invoice_requests_filtered 的筛选参数（不含 p_page_number / p_page_size） */
export async function collectFilteredInvoiceRequestIds(
  client: RpcCapableClient,
  args: Record<string, unknown>,
  options: CollectOptions,
): Promise<CollectResult> {
  return collect(
    async (offset, limit) => {
      const { data, error } = await getInvoiceRequestsFiltered(client, {
        ...args,
        p_page_number: Math.floor(offset / limit) + 1,
        p_page_size: limit,
      });
      const rows = (data as { records?: FilteredRow[] | null } | null)?.records;
      return { rows: rows || [], error };
    },
    options,
  );
}
