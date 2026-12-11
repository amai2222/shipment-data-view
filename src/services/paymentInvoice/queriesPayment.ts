/**
 * 支付 / 发票模块 — 数据访问层（表查询）
 *
 * PaymentAudit / PaymentRequestsList 两个页面不再直接写 supabase.from('xxx')...，
 * 统一经由这里的命名函数调用。
 *
 * 约定：
 *  - client 由调用方传入（页面用 relaxedSupabase），单元测试注入 mock 链。
 *  - 表名、select 列、过滤条件、排序、single 与原页面逐字等价，数据库结构变化时只改这里一处。
 *  - 返回值保持 Supabase 的 { data, error } 形状，页面里的错误处理逻辑不用改。
 */

import type { PostgrestError } from '@supabase/supabase-js';
import type { Database } from '@/integrations/supabase/types';
import type { PlatformTracking } from '@/types';
import { runQuery, type DbCapableClient, type QueryChain } from './queryClient';

type Tables = Database['public']['Tables'];

/** 表查询 / 更新的返回：data 按查询给出准确类型，error 为 PostgREST 错误 */
export interface TableResult<T> {
  data: T | null;
  error: PostgrestError | null;
}

async function runTableQuery<T>(chain: QueryChain): Promise<TableResult<T>> {
  const { data, error } = await runQuery<T>(chain);
  return { data, error: error as PostgrestError | null };
}

/** projects：id、name */
export type ProjectIdNameRow = Pick<Tables['projects']['Row'], 'id' | 'name'>;

/** project_partners：含嵌入的合作链路名（partner_chains!inner，必有值） */
export interface ProjectPartnerWithChainRow {
  project_id: string;
  partner_id: string;
  level: number;
  partner_chains: Pick<Tables['partner_chains']['Row'], 'chain_name'>;
}

/** partners：id、name、full_name */
export type PartnerBasicRow = Pick<Tables['partners']['Row'], 'id' | 'name' | 'full_name'>;

/**
 * logistics_records.external_tracking_numbers 在库里是 jsonb，
 * 历史数据有 PlatformTracking[] / string[] / string[][] 三种格式，页面按顺序兼容。
 */
export type ExternalTrackingNumbers = PlatformTracking[] | string[] | string[][] | null;

/** logistics_records：整行 */
export type LogisticsRecordRow = Omit<Tables['logistics_records']['Row'], 'external_tracking_numbers'> & {
  external_tracking_numbers: ExternalTrackingNumbers;
};

/** partner_chains：chain_name */
export type ChainNameRow = Pick<Tables['partner_chains']['Row'], 'chain_name'>;

/** drivers：id、name、license_plate、phone */
export type DriverBasicRow = Pick<Tables['drivers']['Row'], 'id' | 'name' | 'license_plate' | 'phone'>;

/** payment_requests：request_id */
export type PaymentRequestIdRow = Pick<Tables['payment_requests']['Row'], 'request_id'>;

// ---------------------------------------------------------------------------
// projects
// ---------------------------------------------------------------------------

/** 全部项目（不排序） */
export const listProjects = (client: DbCapableClient): Promise<TableResult<ProjectIdNameRow[]>> =>
  runTableQuery<ProjectIdNameRow[]>(client.from('projects').select('id, name'));

/** 全部项目，按名称排序 */
export const listProjectsOrderedByName = (
  client: DbCapableClient,
  orderOptions?: { ascending?: boolean },
): Promise<TableResult<ProjectIdNameRow[]>> =>
  runTableQuery<ProjectIdNameRow[]>(client.from('projects').select('id, name').order('name', orderOptions));

/** 按 id 取单个项目 */
export const getProjectById = (client: DbCapableClient, projectId: string): Promise<TableResult<ProjectIdNameRow>> =>
  runTableQuery<ProjectIdNameRow>(client.from('projects').select('id, name').eq('id', projectId).single());

// ---------------------------------------------------------------------------
// project_partners / partners
// ---------------------------------------------------------------------------

/** 全部项目合作方配置（只返回挂了合作链路的记录） */
export const listProjectPartnersWithChain = (client: DbCapableClient): Promise<TableResult<ProjectPartnerWithChainRow[]>> =>
  runTableQuery<ProjectPartnerWithChainRow[]>(client.from('project_partners').select(`
          project_id,
          partner_id,
          level,
          partner_chains!inner(chain_name)
        `));

/** 全部合作方的基础信息 */
export const listPartners = (client: DbCapableClient): Promise<TableResult<PartnerBasicRow[]>> =>
  runTableQuery<PartnerBasicRow[]>(client.from('partners').select('id, name, full_name'));

// ---------------------------------------------------------------------------
// logistics_records / partner_chains / drivers
// ---------------------------------------------------------------------------

/** 按 id 取单条运单（整行） */
export const getLogisticsRecordById = (client: DbCapableClient, recordId: string): Promise<TableResult<LogisticsRecordRow>> =>
  runTableQuery<LogisticsRecordRow>(client.from('logistics_records').select('*').eq('id', recordId).single());

/** 按 id 取合作链路名 */
export const getChainNameById = (client: DbCapableClient, chainId: string): Promise<TableResult<ChainNameRow>> =>
  runTableQuery<ChainNameRow>(client.from('partner_chains').select('chain_name').eq('id', chainId).single());

/** 按 id 取司机基础信息 */
export const getDriverById = (client: DbCapableClient, driverId: string): Promise<TableResult<DriverBasicRow>> =>
  runTableQuery<DriverBasicRow>(client.from('drivers').select('id, name, license_plate, phone').eq('id', driverId).single());

// ---------------------------------------------------------------------------
// payment_requests
// ---------------------------------------------------------------------------

/** 某一状态下的全部申请单编号 */
export const listPaymentRequestIdsByStatus = (client: DbCapableClient, status: string): Promise<TableResult<PaymentRequestIdRow[]>> =>
  runTableQuery<PaymentRequestIdRow[]>(client.from('payment_requests').select('request_id').eq('status', status));

/** 若干状态下的全部申请单编号 */
export const listPaymentRequestIdsByStatuses = (client: DbCapableClient, statuses: readonly string[]): Promise<TableResult<PaymentRequestIdRow[]>> =>
  runTableQuery<PaymentRequestIdRow[]>(client.from('payment_requests').select('request_id').in('status', statuses));

/** 把单个申请单置为已审批 */
export const approvePaymentRequestStatus = (client: DbCapableClient, requestRowId: string): Promise<TableResult<null>> =>
  runTableQuery<null>(client.from('payment_requests').update({ status: 'Approved' }).eq('id', requestRowId));

/** 把给定编号的已付款申请单回退为待审批 */
export const resetPaidPaymentRequestsToPending = (
  client: DbCapableClient,
  requestIds: readonly string[],
): Promise<TableResult<null>> =>
  runTableQuery<null>(
    client
      .from('payment_requests')
      .update({ status: 'Pending', updated_at: new Date().toISOString() })
      .in('request_id', requestIds)
      .eq('status', 'Paid'),
  );
