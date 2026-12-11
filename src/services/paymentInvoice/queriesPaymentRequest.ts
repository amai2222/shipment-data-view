/**
 * 支付 / 发票模块 — 数据访问层（表查询，PaymentRequest 页面用）
 *
 * 页面（PaymentRequest）不再直接写 supabase.from('xxx')...，统一经由这里的命名函数调用。
 *
 * 约定：
 *  - 第一个参数是 client（页面传 supabase，测试注入 mock 链）。
 *  - 返回值保持 Supabase 的 { data, error } 形状，页面里的错误处理逻辑不用改。
 *  - 表名、select 列、where 条件、排序、limit 与原页面逐字一致，改字段时同步改这里。
 */

import type { SupabaseClient } from '@supabase/supabase-js';
import type { Database } from '@/integrations/supabase/types';
import { runQuery, type DbCapableClient, type QueryResult } from './queryClient';

type Tables = Database['public']['Tables'];

// ---------------------------------------------------------------------------
// 行类型（能从生成的数据库类型推导的列都从 Tables['xxx']['Row'] 里取）
// ---------------------------------------------------------------------------

/** projects: id, name */
export type ProjectOption = Pick<Tables['projects']['Row'], 'id' | 'name'>;

/** project_partners 内联 partners.name */
export type ProjectPartnerOption = Pick<Tables['project_partners']['Row'], 'partner_id' | 'level'> & {
  partners: Pick<Tables['partners']['Row'], 'name'>;
};

/** partner_chains: id, chain_name, is_default, project_id */
export type PartnerChainOption = Pick<Tables['partner_chains']['Row'], 'id' | 'chain_name' | 'is_default' | 'project_id'>;

/** partner_chains: id, chain_name, is_default */
export type PartnerChainOptionBrief = Pick<Tables['partner_chains']['Row'], 'id' | 'chain_name' | 'is_default'>;

/**
 * logistics_records: payment_status, invoice_status, chain_id
 * logistics_records 表没有 chain_name 列，链路名称要用 chain_id 去 partner_chains 查（见 getPartnerChainNameById）。
 */
export type RecordStatusWithChain = Pick<Tables['logistics_records']['Row'], 'payment_status' | 'invoice_status' | 'chain_id'>;

/** partner_chains: chain_name */
export type PartnerChainName = Pick<Tables['partner_chains']['Row'], 'chain_name'>;

/** logistics_partner_costs: partner_id, level */
export type PartnerLevelCost = Pick<Tables['logistics_partner_costs']['Row'], 'partner_id' | 'level'>;

/** logistics_partner_costs: payable_amount */
export type PartnerPayableAmount = Pick<Tables['logistics_partner_costs']['Row'], 'payable_amount'>;

/** logistics_records: payment_status, invoice_status */
export type RecordStatusFields = Pick<Tables['logistics_records']['Row'], 'payment_status' | 'invoice_status'>;

/** 定位一条合作方成本记录的三个条件 */
export interface PartnerCostKey {
  logisticsRecordId: string;
  partnerId: string;
  level: number;
}

/**
 * 严格类型的 Supabase 客户端在类型层面赋不了 DbCapableClient：
 * from() 返回的 PostgrestQueryBuilder 只有 select / insert / update / delete，
 * eq / order / limit 等要链到后面一步才出现；运行时的链式方法与 QueryChain 完全一致。
 * 这里集中做一次类型断言，页面和测试都只依赖 DbCapableClient。
 */
export const asDbClient = (client: SupabaseClient): DbCapableClient => client as unknown as DbCapableClient;

// ---------------------------------------------------------------------------
// 筛选选项
// ---------------------------------------------------------------------------

/** 全部项目（按名称排序） */
export const listProjectOptions = (client: DbCapableClient): Promise<QueryResult<ProjectOption[]>> =>
  runQuery<ProjectOption[]>(client.from('projects').select('id, name').order('name'));

/** 全部项目合作方（内联 partners.name） */
export const listProjectPartners = (client: DbCapableClient): Promise<QueryResult<ProjectPartnerOption[]>> =>
  runQuery<ProjectPartnerOption[]>(client.from('project_partners').select(`partner_id, level, partners!inner(name)`));

// ---------------------------------------------------------------------------
// 合作链路
// ---------------------------------------------------------------------------

/** 某项目的全部合作链路（is_default 降序） */
export const listPartnerChainsByProject = (client: DbCapableClient, projectId: string): Promise<QueryResult<PartnerChainOption[]>> =>
  runQuery<PartnerChainOption[]>(
    client.from('partner_chains').select('id, chain_name, is_default, project_id').eq('project_id', projectId).order('is_default', { ascending: false }),
  );

/** 批量修改链路弹窗用的某项目合作链路（is_default 降序） */
export const listPartnerChainsForBatch = (client: DbCapableClient, projectId: string): Promise<QueryResult<PartnerChainOptionBrief[]>> =>
  runQuery<PartnerChainOptionBrief[]>(
    client.from('partner_chains').select('id, chain_name, is_default').eq('project_id', projectId).order('is_default', { ascending: false }),
  );

// ---------------------------------------------------------------------------
// 运单状态
// ---------------------------------------------------------------------------

/** 单条运单的支付 / 开票状态 */
export const getRecordStatus = (client: DbCapableClient, recordId: string): Promise<QueryResult<RecordStatusFields>> =>
  runQuery<RecordStatusFields>(
    client.from('logistics_records').select('payment_status, invoice_status').eq('id', recordId).single(),
  );

/** 单条运单的支付 / 开票状态及当前合作链路 id */
export const getRecordStatusWithChain = (client: DbCapableClient, recordId: string): Promise<QueryResult<RecordStatusWithChain>> =>
  runQuery<RecordStatusWithChain>(
    client.from('logistics_records').select('payment_status, invoice_status, chain_id').eq('id', recordId).single(),
  );

/** 按 id 读取合作链路名称（运单表只存 chain_id） */
export const getPartnerChainNameById = (client: DbCapableClient, chainId: string): Promise<QueryResult<PartnerChainName>> =>
  runQuery<PartnerChainName>(client.from('partner_chains').select('chain_name').eq('id', chainId).single());

// ---------------------------------------------------------------------------
// 合作方运费（logistics_partner_costs）
// ---------------------------------------------------------------------------

/** 运单的最高级合作方（level 降序取第一条） */
export const getTopLevelPartnerCost = (client: DbCapableClient, logisticsRecordId: string): Promise<QueryResult<PartnerLevelCost[]>> =>
  runQuery<PartnerLevelCost[]>(
    client.from('logistics_partner_costs').select('partner_id, level').eq('logistics_record_id', logisticsRecordId).order('level', { ascending: false }).limit(1),
  );

/** 读取某条合作方成本的应付金额 */
export const getPartnerPayableAmount = (client: DbCapableClient, key: PartnerCostKey): Promise<QueryResult<PartnerPayableAmount>> =>
  runQuery<PartnerPayableAmount>(
    client
      .from('logistics_partner_costs')
      .select('payable_amount')
      .eq('logistics_record_id', key.logisticsRecordId)
      .eq('partner_id', key.partnerId)
      .eq('level', key.level)
      .single(),
  );

/** 清除某条合作方成本的手动修改标记 */
export const clearPartnerCostManualFlag = (client: DbCapableClient, key: PartnerCostKey): Promise<QueryResult<null>> =>
  runQuery<null>(
    client
      .from('logistics_partner_costs')
      .update({ is_manually_modified: false, updated_at: new Date().toISOString() })
      .eq('logistics_record_id', key.logisticsRecordId)
      .eq('partner_id', key.partnerId)
      .eq('level', key.level),
  );

/** 修改某条合作方成本的应付金额，并标记为用户手动修改 */
export const updatePartnerPayableAmount = (
  client: DbCapableClient,
  key: PartnerCostKey,
  payableAmount: number,
): Promise<QueryResult<null>> =>
  runQuery<null>(
    client
      .from('logistics_partner_costs')
      .update({ payable_amount: payableAmount, is_manually_modified: true, updated_at: new Date().toISOString() })
      .eq('logistics_record_id', key.logisticsRecordId)
      .eq('partner_id', key.partnerId)
      .eq('level', key.level),
  );

// ---------------------------------------------------------------------------
// 司机应收（logistics_records）
// ---------------------------------------------------------------------------

/** 更新运单的司机应收金额 */
export const updateRecordPayableCost = (client: DbCapableClient, recordId: string, payableCost: number): Promise<QueryResult<null>> =>
  runQuery<null>(client.from('logistics_records').update({ payable_cost: payableCost, updated_at: new Date().toISOString() }).eq('id', recordId));
