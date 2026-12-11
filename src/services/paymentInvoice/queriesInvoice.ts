/**
 * 支付 / 发票模块 — 数据访问层（表查询，PaymentInvoice / InvoiceAudit 页面用）
 *
 * 页面（财务收款 PaymentInvoice、开票审核 InvoiceAudit）不再直接写 supabase.from('xxx')...，
 * 统一经由这里的命名函数调用。
 *
 * 约定：
 *  - 第一个参数是 client（页面传 supabase，测试注入 mock 链）。
 *  - 返回值保持 Supabase 的 { data, error } 形状，页面里的错误处理逻辑不用改。
 *  - 表名、select 列、where 条件、排序、single 与原页面逐字一致，改字段时同步改这里。
 *  - 两个页面里逐字相同的查询合并为同一个函数；只差几列的近似查询各自保留，不改变原有 select 列。
 */

import type { Database } from '@/integrations/supabase/types';
import type { PlatformTracking } from '@/types';
import { runQuery, type DbCapableClient, type QueryResult } from './queryClient';

// ---------------------------------------------------------------------------
// 行类型（能从生成的数据库类型推导的列都从生成的 Row 里取）
// ---------------------------------------------------------------------------

type TableRow<T extends keyof Database['public']['Tables']> = Database['public']['Tables'][T]['Row'];

/** projects: id, name */
export type ProjectOption = Pick<TableRow<'projects'>, 'id' | 'name'>;

/** projects: name */
export type ProjectNameOnly = Pick<TableRow<'projects'>, 'name'>;

/** drivers: id, name */
export type DriverOption = Pick<TableRow<'drivers'>, 'id' | 'name'>;

/** drivers: id, name, license_plate */
export type DriverOptionWithPlate = Pick<TableRow<'drivers'>, 'id' | 'name' | 'license_plate'>;

/** drivers: id, name, license_plate, phone */
export type DriverContact = Pick<TableRow<'drivers'>, 'id' | 'name' | 'license_plate' | 'phone'>;

/** partner_chains: chain_name */
export type PartnerChainName = Pick<TableRow<'partner_chains'>, 'chain_name'>;

/** invoice_requests: id */
export type InvoiceRequestId = Pick<TableRow<'invoice_requests'>, 'id'>;

/** invoice_request_details: * */
export type InvoiceRequestDetailRow = TableRow<'invoice_request_details'>;

/** partner_bank_details: tax_number, full_name */
export type PartnerBankTaxInfo = Pick<TableRow<'partner_bank_details'>, 'tax_number' | 'full_name'>;

/**
 * logistics_records.external_tracking_numbers 的实际形态。
 * 生成的类型写的是 string[] | null，但页面按三种形态处理（PlatformTracking[]、string[][]、用 | 分隔的字符串），
 * 这里按页面实际依赖的运行时形态声明。
 */
export type ExternalTrackingNumbers = (string | string[] | PlatformTracking)[] | null;

/** logistics_records: * */
export type LogisticsRecordRow = Omit<TableRow<'logistics_records'>, 'external_tracking_numbers'> & {
  external_tracking_numbers: ExternalTrackingNumbers;
};

/** logistics_records: id, auto_number, project_id, driver_id, loading_location, unloading_location, loading_date, loading_weight */
export type LogisticsRecordForPrintForm = Pick<
  LogisticsRecordRow,
  'id' | 'auto_number' | 'project_id' | 'driver_id' | 'loading_location' | 'unloading_location' | 'loading_date' | 'loading_weight'
>;

/** logistics_records: 上面一组列 + license_plate */
export type LogisticsRecordForPrintFormWithPlate = LogisticsRecordForPrintForm & Pick<LogisticsRecordRow, 'license_plate'>;

/** logistics_records: id, auto_number, driver_name, license_plate, loading_location, unloading_location, loading_date, loading_weight, payable_cost */
export type LogisticsRecordForDetailModal = Pick<
  LogisticsRecordRow,
  'id' | 'auto_number' | 'driver_name' | 'license_plate' | 'loading_location' | 'unloading_location' | 'loading_date' | 'loading_weight' | 'payable_cost'
>;

/** logistics_records: 上面一组列 + external_tracking_numbers, other_platform_names */
export type LogisticsRecordForDetailModalWithTrackings = LogisticsRecordForDetailModal &
  Pick<LogisticsRecordRow, 'external_tracking_numbers' | 'other_platform_names'>;

// ---------------------------------------------------------------------------
// 项目
// ---------------------------------------------------------------------------

/** 全部项目（按名称升序）— 两个页面的项目下拉 */
export const listProjectsOrderedByName = (client: DbCapableClient): Promise<QueryResult<ProjectOption[]>> =>
  runQuery<ProjectOption[]>(client.from('projects').select('id, name').order('name', { ascending: true }));

/** 全部项目（不排序）— 查看开票申请表时把 project_id 映射成项目名 */
export const listProjects = (client: DbCapableClient): Promise<QueryResult<ProjectOption[]>> =>
  runQuery<ProjectOption[]>(client.from('projects').select('id, name'));

/** 按 ID 取项目（运单详情用） */
export const getProjectById = (client: DbCapableClient, projectId: string): Promise<QueryResult<ProjectOption>> =>
  runQuery<ProjectOption>(client.from('projects').select('id, name').eq('id', projectId).single());

/** 按 ID 只取项目名称（运单详情用） */
export const getProjectNameById = (client: DbCapableClient, projectId: string): Promise<QueryResult<ProjectNameOnly>> =>
  runQuery<ProjectNameOnly>(client.from('projects').select('name').eq('id', projectId).single());

// ---------------------------------------------------------------------------
// 司机
// ---------------------------------------------------------------------------

/** 全部司机（id, name）— 查看开票申请表时把 driver_id 映射成司机姓名 */
export const listDrivers = (client: DbCapableClient): Promise<QueryResult<DriverOption[]>> =>
  runQuery<DriverOption[]>(client.from('drivers').select('id, name'));

/** 全部司机（含车牌号）— 查看开票申请表时把 driver_id 映射成司机姓名 */
export const listDriversWithPlate = (client: DbCapableClient): Promise<QueryResult<DriverOptionWithPlate[]>> =>
  runQuery<DriverOptionWithPlate[]>(client.from('drivers').select('id, name, license_plate'));

/** 按 ID 取司机姓名、车牌、电话（运单详情用） */
export const getDriverContactById = (client: DbCapableClient, driverId: string): Promise<QueryResult<DriverContact>> =>
  runQuery<DriverContact>(client.from('drivers').select('id, name, license_plate, phone').eq('id', driverId).single());

// ---------------------------------------------------------------------------
// 合作链路名称
// ---------------------------------------------------------------------------

/** 按 ID 取 partner_chains.chain_name（运单详情用） */
export const getPartnerChainNameById = (client: DbCapableClient, chainId: string): Promise<QueryResult<PartnerChainName>> =>
  runQuery<PartnerChainName>(client.from('partner_chains').select('chain_name').eq('id', chainId).single());

// ---------------------------------------------------------------------------
// 开票申请单（invoice_requests）
// ---------------------------------------------------------------------------

/** 取指定状态的申请单 ID（"选择全部"时批量回滚 / 作废用） */
export const listInvoiceRequestIdsByStatus = (client: DbCapableClient, statuses: string[]): Promise<QueryResult<InvoiceRequestId[]>> =>
  runQuery<InvoiceRequestId[]>(client.from('invoice_requests').select('id').in('status', statuses));

/** 把申请单状态回滚为待审批（取消审批用；不带 select，data 为 null） */
export const updateInvoiceRequestStatusToPending = (client: DbCapableClient, requestNumber: string): Promise<QueryResult<null>> =>
  runQuery<null>(client.from('invoice_requests').update({ status: 'Pending' }).eq('request_number', requestNumber));

// ---------------------------------------------------------------------------
// 开票申请单明细（invoice_request_details）
// ---------------------------------------------------------------------------

/** 某张申请单的全部明细 */
export const listInvoiceRequestDetails = (client: DbCapableClient, invoiceRequestId: string): Promise<QueryResult<InvoiceRequestDetailRow[]>> =>
  runQuery<InvoiceRequestDetailRow[]>(client.from('invoice_request_details').select('*').eq('invoice_request_id', invoiceRequestId));

// ---------------------------------------------------------------------------
// 合作方开票信息（partner_bank_details）
// ---------------------------------------------------------------------------

/** 按合作方 ID 取税号和全称（partner_id 一对一） */
export const getPartnerBankTaxInfo = (client: DbCapableClient, partnerId: string): Promise<QueryResult<PartnerBankTaxInfo>> =>
  runQuery<PartnerBankTaxInfo>(client.from('partner_bank_details').select('tax_number, full_name').eq('partner_id', partnerId).single());

// ---------------------------------------------------------------------------
// 运单（logistics_records）
// ---------------------------------------------------------------------------

/** 按 ID 取整条运单（运单详情用） */
export const getLogisticsRecordById = (client: DbCapableClient, recordId: string): Promise<QueryResult<LogisticsRecordRow>> =>
  runQuery<LogisticsRecordRow>(client.from('logistics_records').select('*').eq('id', recordId).single());

/** 批量取运单（带 project_id / driver_id，不含车牌号）— 查看开票申请表用 */
export const listLogisticsRecordsForPrintForm = (client: DbCapableClient, recordIds: string[]): Promise<QueryResult<LogisticsRecordForPrintForm[]>> =>
  runQuery<LogisticsRecordForPrintForm[]>(
    client
      .from('logistics_records')
      .select('id, auto_number, project_id, driver_id, loading_location, unloading_location, loading_date, loading_weight')
      .in('id', recordIds),
  );

/** 批量取运单（带 project_id / driver_id / license_plate）— 查看开票申请表用 */
export const listLogisticsRecordsForPrintFormWithPlate = (client: DbCapableClient, recordIds: string[]): Promise<QueryResult<LogisticsRecordForPrintFormWithPlate[]>> =>
  runQuery<LogisticsRecordForPrintFormWithPlate[]>(
    client
      .from('logistics_records')
      .select('id, auto_number, project_id, driver_id, license_plate, loading_location, unloading_location, loading_date, loading_weight')
      .in('id', recordIds),
  );

/** 批量取运单（带司机姓名、车牌、司机应收）— 申请单详情弹窗用 */
export const listLogisticsRecordsForDetailModal = (client: DbCapableClient, recordIds: string[]): Promise<QueryResult<LogisticsRecordForDetailModal[]>> =>
  runQuery<LogisticsRecordForDetailModal[]>(
    client
      .from('logistics_records')
      .select('id, auto_number, driver_name, license_plate, loading_location, unloading_location, loading_date, loading_weight, payable_cost')
      .in('id', recordIds),
  );

/** 批量取运单（上面一组列 + 其他平台运单号）— 申请单详情弹窗用 */
export const listLogisticsRecordsForDetailModalWithTrackings = (
  client: DbCapableClient,
  recordIds: string[],
): Promise<QueryResult<LogisticsRecordForDetailModalWithTrackings[]>> =>
  runQuery<LogisticsRecordForDetailModalWithTrackings[]>(
    client
      .from('logistics_records')
      .select('id, auto_number, driver_name, license_plate, loading_location, unloading_location, loading_date, loading_weight, payable_cost, external_tracking_numbers, other_platform_names')
      .in('id', recordIds),
  );
