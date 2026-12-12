import { useState, useEffect, useCallback } from 'react';
import { relaxedSupabase as supabase } from '@/lib/supabase-helpers';
import { Card, CardContent, CardHeader, CardTitle } from '@/components/ui/card';
import { Badge } from '@/components/ui/badge';
import { Button } from '@/components/ui/button';
import { Dialog, DialogContent, DialogHeader, DialogTitle, DialogDescription } from '@/components/ui/dialog';
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
// import { Loader2, FileText, Eye, AlertCircle, Send, FileText as FileTextIcon, Banknote } from 'lucide-react';
import { Banknote } from 'lucide-react';

// 简单的图标占位符组件
const Loader2 = ({ className }: { className?: string }) => <span className={className}>⏳</span>;
const FileText = ({ className }: { className?: string }) => <span className={className}>📄</span>;
const FileTextIcon = ({ className }: { className?: string }) => <span className={className}>📄</span>;
const Eye = ({ className }: { className?: string }) => <span className={className}>👁️</span>;
const AlertCircle = ({ className }: { className?: string }) => <span className={className}>⚠️</span>;
const Send = ({ className }: { className?: string }) => <span className={className}>📤</span>;
const Users = ({ className }: { className?: string }) => <span className={className}>👥</span>;
const RotateCcw = ({ className }: { className?: string }) => <span className={className}>🔄</span>;
import { MobilePaymentApproval } from '@/components/mobile/MobilePaymentApproval';
import { useToast } from '@/hooks/use-toast';
// ✅ 修改：移除日期转换函数，直接传递中国时区日期字符串给后端
import { format } from 'date-fns';
import { MobileLayout } from '@/components/mobile/MobileLayout';
import { MobileCard } from '@/components/mobile/MobileCard';
import { MobilePullToRefresh } from '@/components/mobile/MobilePullToRefresh';
import { MobileSkeletonLoader } from '@/components/mobile/MobileSkeletonLoader';
import { triggerHaptic } from '@/utils/mobile';
import { MobileConfirmDialog } from '@/components/mobile/MobileConfirmDialog';
import { MobileHTMLPreviewDialog } from '@/components/mobile/MobileHTMLPreviewDialog';
import { Input } from '@/components/ui/input';
import { Label } from '@/components/ui/label';
import { Calendar } from '@/components/ui/calendar';
import { Popover, PopoverContent, PopoverTrigger } from '@/components/ui/popover';
import { CalendarIcon, X } from 'lucide-react';
import { zhCN } from 'date-fns/locale';
import { cn } from '@/lib/utils';
import { useUnifiedPermissions } from '@/hooks/useUnifiedPermissions';
import * as paymentApi from '@/services/paymentInvoiceApi';

// 简单的图标占位符组件
const Search = ({ className }: { className?: string }) => <span className={className}>🔍</span>;

interface PaymentRequest {
  id: string;
  created_at: string;
  request_id: string;
  status: 'Pending' | 'Approved' | 'Paid' | 'Rejected';
  notes: string | null;
  logistics_record_ids: string[];
  record_count: number;
  max_amount?: number; // 申请金额（最高金额）
}

interface LogisticsRecordDetail {
  id: string;
  auto_number: string;
  driver_name: string;
  license_plate: string;
  loading_location: string;
  unloading_location: string;
  loading_date: string;
  loading_weight: number | null;
  payable_amount: number | null;
}

interface PartnerTotal {
  partner_id: string;
  partner_name: string;
  total_amount: number;
  level: number;
}
interface PaymentRequestData {
  id: string;
  request_id: string;
  status: string;
  notes: string | null;
  logistics_record_ids: string[];
  record_count: number;
  max_amount?: number;
  created_at: string;
  total_count?: number; // 分页查询返回的总记录数
}
interface PaymentRequestV2Response {
  records?: Array<{
    id: string;
    auto_number?: string;
    project_name: string;
    driver_name?: string;
    license_plate?: string;
    driver_phone?: string;
    loading_location?: string;
    unloading_location?: string;
    loading_date?: string;
    unloading_date?: string | null;
    loading_weight?: number | null;
    payable_cost?: number; // 司机应收金额
    partner_costs?: Array<{
      partner_id: string;
      partner_name: string;
      full_name?: string;
      bank_account?: string;
      bank_name?: string;
      branch_name?: string;
      payable_amount: number;
      level?: number;
    }>;
    [key: string]: unknown;
  }>;
}
interface PaymentSheet {
  paying_partner_id: string;
  paying_partner_full_name: string;
  paying_partner_bank_account: string;
  paying_partner_bank_name: string;
  paying_partner_branch_name: string;
  record_count: number;
  total_payable: number;
  project_name: string;
  chain_name?: string; // 合作方链名称（可选）
  records: Array<{
    record: {
      id: string;
      auto_number: string;
      project_name: string;
      unloading_date: string | null;
      loading_date?: string; // 添加 loading_date 字段
      [key: string]: unknown;
    };
    payable_amount: number;
  }>;
}
interface LogisticsRecordWithPartners {
  id: string;
  auto_number: string;
  project_name: string;
  unloading_date: string | null;
  partner_costs?: Array<{
    partner_id: string;
    level: number;
    payable_amount: number;
    [key: string]: unknown;
  }>;
  [key: string]: unknown;
}
interface RPCResponse {
  updated_waybills?: number;
  updated_partner_costs?: number;
  waybill_count?: number;
}

export default function MobilePaymentRequestsList() {
  const [requests, setRequests] = useState<PaymentRequest[]>([]);
  const [loading, setLoading] = useState(true);
  const [exportingId, setExportingId] = useState<string | null>(null);
  const { toast } = useToast();
  const { hasButtonAccess } = useUnifiedPermissions();
  const [isModalOpen, setIsModalOpen] = useState(false);
  const [selectedRequest, setSelectedRequest] = useState<PaymentRequest | null>(null);
  const [modalRecords, setModalRecords] = useState<LogisticsRecordDetail[]>([]);
  const [modalContentLoading, setModalContentLoading] = useState(false);
  const [partnerTotals, setPartnerTotals] = useState<PartnerTotal[]>([]);
  const [showApprovalPage, setShowApprovalPage] = useState<PaymentRequest | null>(null);
  
  // HTML预览对话框状态
  const [htmlPreviewDialog, setHtmlPreviewDialog] = useState<{
    open: boolean;
    title: string;
    htmlContent: string;
  }>({
    open: false,
    title: '',
    htmlContent: ''
  });
  
  // 筛选器状态
  const [filters, setFilters] = useState({
    requestId: '',
    waybillNumber: '',
    driverName: '',
    loadingDate: null as Date | null,
    status: ''
  });
  const [showFilters, setShowFilters] = useState(false);
  
  // 分页状态
  const [currentPage, setCurrentPage] = useState(1);
  const [pageSize, setPageSize] = useState(20);
  const [totalPages, setTotalPages] = useState(0);
  const [totalCount, setTotalCount] = useState(0);

  const fetchPaymentRequests = useCallback(async () => {
    setLoading(true);
    try {
      // 使用后端筛选函数
      // ✅ 修改：使用新的后端函数，直接传递中国时区日期字符串
      const { data, error } = await supabase.rpc('get_payment_requests_filtered_1120', {
        p_request_id: filters.requestId || null,
        p_waybill_number: filters.waybillNumber || null,
        p_driver_name: filters.driverName || null,
        p_loading_date: filters.loadingDate ? format(filters.loadingDate, 'yyyy-MM-dd') : null,
        p_status: filters.status || null,
        p_limit: pageSize,
        p_offset: (currentPage - 1) * pageSize
      });

      if (error) throw error;
      
      // 处理返回的数据
      const requestsData = (data as PaymentRequestData[]) || [];
      setRequests(requestsData.map(item => ({
        id: item.id,
        created_at: item.created_at,
        request_id: item.request_id,
        status: item.status as PaymentRequest['status'],
        notes: item.notes,
        logistics_record_ids: item.logistics_record_ids,
        record_count: item.record_count
      })));
      
      // 设置总数和总页数
      if (requestsData.length > 0) {
        const totalCount = requestsData[0].total_count || 0;
        setTotalCount(totalCount);
        setTotalPages(Math.ceil(totalCount / pageSize));
      } else {
        setTotalCount(0);
        setTotalPages(0);
      }
    } catch (error) {
      console.error("加载付款申请列表失败:", error);
      toast({ 
        title: "错误", 
        description: `加载付款申请列表失败: ${error instanceof Error ? error.message : String(error)}`, 
        variant: "destructive" 
      });
    } finally {
      setLoading(false);
    }
  }, [toast, filters, currentPage, pageSize]);

  useEffect(() => {
    fetchPaymentRequests();
  }, [fetchPaymentRequests]);

  // 筛选器处理函数
  const handleFilterChange = (key: string, value: string | Date | null) => {
    setFilters(prev => ({ ...prev, [key]: value }));
  };

  const clearFilters = () => {
    setFilters({
      requestId: '',
      waybillNumber: '',
      driverName: '',
      loadingDate: null,
      status: ''
    });
  };

  const hasActiveFilters = filters.requestId || filters.waybillNumber || filters.driverName || filters.loadingDate || filters.status;

  // 分页处理函数
  const handlePageChange = (page: number) => {
    if (page >= 1 && page <= totalPages) {
      setCurrentPage(page);
    }
  };

  const handlePageSizeChange = (newPageSize: number) => {
    setPageSize(newPageSize);
    setCurrentPage(1); // 重置到第一页
  };

  const getStatusBadge = (status: PaymentRequest['status']) => {
    switch (status) {
      case 'Pending': 
        return <Badge className="bg-gradient-to-r from-gray-100 to-gray-200 text-gray-700 border-0 shadow-sm px-3 py-1 text-sm font-medium">⏰ 待审核</Badge>;
      case 'Approved': 
        return <Badge className="bg-gradient-to-r from-blue-500 to-blue-600 text-white border-0 shadow-md px-3 py-1 text-sm font-medium">✅ 已审批待支付</Badge>;
      case 'Paid': 
        return <Badge className="bg-gradient-to-r from-green-500 to-emerald-600 text-white border-0 shadow-md px-3 py-1 text-sm font-medium">🎉 已支付</Badge>;
      default: return <Badge>{status}</Badge>;
    }
  };

  const handlePayment = async (req: PaymentRequest) => {
    // 权限检查
    if (!hasButtonAccess('finance.pay_payment')) {
      toast({ 
        title: '权限不足', 
        description: '您没有完成付款的权限。请联系管理员在权限管理中分配 "finance.pay_payment" 权限。', 
        variant: 'destructive' 
      });
      return;
    }

    try {
      setExportingId(req.id);
      
      // 调用新的付款函数（会同时更新申请单和运单状态）
      const { data, error } = await supabase.rpc('pay_payment_request_1126', {
        p_request_id: req.request_id
      });

      if (error) throw error;

      const result = data as { success: boolean; message: string; updated_count: number };
      toast({ 
        title: '付款成功', 
        description: result.message || `付款完成，${result.updated_count}条运单状态已更新为"已支付"` 
      });
      
      // 刷新数据
      fetchPaymentRequests();
    } catch (error) {
      console.error('付款操作失败:', error);
      const errorMessage = error instanceof Error ? error.message : String(error);
      toast({ title: '付款操作失败', description: errorMessage, variant: 'destructive' });
    } finally {
      setExportingId(null);
    }
  };

  const handleCancelPayment = async (req: PaymentRequest) => {
    // 权限检查
    if (!hasButtonAccess('finance.cancel_payment')) {
      toast({ 
        title: '权限不足', 
        description: '您没有取消付款申请的权限。请联系管理员在权限管理中分配 "finance.cancel_payment" 权限。', 
        variant: 'destructive' 
      });
      return;
    }

    try {
      setExportingId(req.id);
      
      // 取消付款状态
      const { data, error } = await supabase.rpc('void_payment_for_request_1126', {
        p_request_id: req.request_id,
        p_cancel_reason: '手动取消付款'
      });

      if (error) throw error;

      // 后端对不满足条件的申请单（如已不是已付款）返回 success:false，不能提示成功
      const cancelResult = data as { success?: boolean; message?: string } | null;
      if (cancelResult && cancelResult.success === false) {
        toast({ title: '取消付款失败', description: cancelResult.message || '该申请单当前状态不能取消付款', variant: 'destructive' });
        fetchPaymentRequests();
        return;
      }
      toast({ 
        title: '取消付款成功', 
        description: `已取消 ${(data as RPCResponse)?.waybill_count || 0} 条运单的付款状态，申请单已回到"已审批待支付"。` 
      });
      
      // 刷新数据
      fetchPaymentRequests();
    } catch (error) {
      console.error('取消付款操作失败:', error);
      const errorMessage = error instanceof Error ? error.message : String(error);
      toast({ title: '取消付款失败', description: errorMessage, variant: 'destructive' });
    } finally {
      setExportingId(null);
    }
  };

  const handleViewDetails = useCallback(async (request: PaymentRequest) => {
    setSelectedRequest(request);
    setIsModalOpen(true);
    setModalContentLoading(true);
    setModalRecords([]);
    setPartnerTotals([]);

    try {
      const { data: rpcData, error } = await supabase.rpc('get_payment_request_data_v2_1124', {
        p_record_ids: request.logistics_record_ids,
      });

      if (error) throw error;

      const rawRecords = (rpcData as PaymentRequestV2Response)?.records || [];
      
      const totalsMap = new Map<string, PartnerTotal>();
      let maxLevel = -1;
      
      rawRecords.forEach((rec) => {
        (rec.partner_costs || []).forEach((cost) => {
          const level = cost.level ?? 0; 
          if (level > maxLevel) {
            maxLevel = level;
          }
          const partnerId = cost.partner_id;
          if (!totalsMap.has(partnerId)) {
            totalsMap.set(partnerId, {
              partner_id: partnerId,
              partner_name: cost.full_name || cost.partner_name,
              total_amount: 0,
              level: level,
            });
          }
          const partnerData = totalsMap.get(partnerId)!;
          partnerData.total_amount += Number(cost.payable_amount || 0);
        });
      });
      
      const filteredTotals = Array.from(totalsMap.values()).filter(
        pt => pt.level < maxLevel
      ).sort((a, b) => (b.total_amount || 0) - (a.total_amount || 0));
      
      setPartnerTotals(filteredTotals);

      const detailedRecords = rawRecords.map((rec) => {
        return {
          id: rec.id,
          auto_number: rec.auto_number,
          driver_name: rec.driver_name,
          license_plate: rec.license_plate,
          loading_location: rec.loading_location,
          unloading_location: rec.unloading_location,
          loading_date: rec.loading_date,
          loading_weight: rec.loading_weight,
          payable_amount: rec.payable_cost || 0, // 使用运单的司机应收金额，而不是所有合作方应付金额的总和
        };
      });
      
      setModalRecords(detailedRecords);

    } catch (error) {
      console.error('获取运单详情失败:', error);
      toast({
        title: '获取详情失败',
        description: error instanceof Error ? error.message : String(error),
        variant: 'destructive',
      });
      setIsModalOpen(false);
    } finally {
      setModalContentLoading(false);
    }
  }, [toast]);

  const formatCurrency = (value: number) => 
    (value || 0).toLocaleString('zh-CN', { style: 'currency', currency: 'CNY' });

  const handleApproval = async (req: PaymentRequest) => {
    // 权限检查（与按钮显示条件一致）
    if (!hasButtonAccess('finance.approve_payment')) {
      toast({
        title: '权限不足',
        description: '您没有审批付款申请的权限。请联系管理员在权限管理中分配 "finance.approve_payment" 权限。',
        variant: 'destructive'
      });
      return;
    }

    try {
      setExportingId(req.id);

      // 走后端审批函数（传单个申请单号）：由后端校验权限并同步运单状态，非待审批的申请单会被跳过
      const { data, error } = await paymentApi.batchApprovePaymentRequests(supabase, {
        p_request_ids: [req.request_id]
      });

      if (error) throw error;

      const result = data as { success: boolean; message: string; approved_count: number };
      if (result.approved_count > 0) {
        toast({ title: "审批成功", description: "付款申请已审批通过" });
      } else {
        toast({ title: "审批未完成", description: "该申请单不是待审批状态，未做审批", variant: "destructive" });
      }
      fetchPaymentRequests();
    } catch (error) {
      console.error('审批操作失败:', error);
      toast({ title: "审批失败", description: error instanceof Error ? error.message : "操作失败，请重试", variant: "destructive" });
    } finally {
      setExportingId(null);
    }
  };

  // 如果显示审批页面，渲染 MobilePaymentApproval
  if (showApprovalPage) {
    return (
      <MobilePaymentApproval
        paymentRequestId={showApprovalPage.id}
        amount={partnerTotals.reduce((sum, pt) => sum + pt.total_amount, 0)}
        description={`付款申请单 ${showApprovalPage.request_id} - ${showApprovalPage.record_count} 条运单`}
        onApprovalSubmitted={() => {
          fetchPaymentRequests();
          setShowApprovalPage(null);
          toast({ title: "提交成功", description: "企业微信审批已提交" });
        }}
        onBack={() => setShowApprovalPage(null)}
      />
    );
  }

  if (loading) {
    return (
      <MobileLayout>
        <div className="flex justify-center items-center py-8">
          <div className="animate-spin rounded-full h-8 w-8 border-b-2 border-primary"></div>
        </div>
      </MobileLayout>
    );
  }

  return (
    <MobileLayout>
      <div className="space-y-4">
        {/* 页面标题 */}
        <MobileCard>
          <CardHeader className="pb-3">
            <CardTitle className="text-lg flex items-center gap-2">
              <FileText className="h-5 w-5 text-primary" />
              付款申请单
            </CardTitle>
            <p className="text-sm text-muted-foreground">查看和管理付款申请批次</p>
          </CardHeader>
        </MobileCard>

        {/* 筛选器 */}
        <MobileCard>
          <CardHeader>
            <div className="flex items-center justify-between">
              <CardTitle className="text-base">筛选条件</CardTitle>
              <Button
                variant="outline"
                size="sm"
                onClick={() => setShowFilters(!showFilters)}
                className="flex items-center gap-2"
              >
                <Search className="h-4 w-4" />
                {showFilters ? '隐藏' : '显示'}
                {hasActiveFilters && <Badge variant="secondary">已筛选</Badge>}
              </Button>
            </div>
          </CardHeader>
          {showFilters && (
            <CardContent>
              <div className="space-y-4">
                {/* 申请单号筛选 */}
                <div className="space-y-2">
                  <Label htmlFor="requestId">申请单号</Label>
                  <Input
                    id="requestId"
                    placeholder="输入申请单号"
                    value={filters.requestId}
                    onChange={(e) => handleFilterChange('requestId', e.target.value)}
                  />
                </div>

                {/* 运单号筛选 */}
                <div className="space-y-2">
                  <Label htmlFor="waybillNumber" className="flex items-center gap-2">
                    <FileText className="h-4 w-4" />
                    运单号
                  </Label>
                  <div className="flex gap-2">
                    <Input
                      id="waybillNumber"
                      placeholder="输入运单编号,多个用逗号分隔..."
                      value={filters.waybillNumber}
                      onChange={(e) => handleFilterChange('waybillNumber', e.target.value)}
                      onKeyDown={(e) => {
                        if (e.key === 'Enter') {
                          fetchPaymentRequests();
                        }
                      }}
                      className="flex-1"
                    />
                    <Button
                      type="button"
                      variant="outline"
                      size="sm"
                      onClick={fetchPaymentRequests}
                      className="px-3"
                    >
                      <FileText className="h-4 w-4" />
                    </Button>
                  </div>
                  <p className="text-xs text-muted-foreground">
                    支持多个运单编号查询,用逗号分隔,按回车快速搜索
                  </p>
                </div>

                {/* 司机筛选 */}
                <div className="space-y-2">
                  <Label htmlFor="driverName" className="flex items-center gap-2">
                    <Users className="h-4 w-4" />
                    司机
                  </Label>
                  <div className="flex gap-2">
                    <Input
                      id="driverName"
                      placeholder="司机姓名..."
                      value={filters.driverName}
                      onChange={(e) => handleFilterChange('driverName', e.target.value)}
                      onKeyDown={(e) => {
                        if (e.key === 'Enter') {
                          fetchPaymentRequests();
                        }
                      }}
                      className="flex-1"
                    />
                    <Button
                      type="button"
                      variant="outline"
                      size="sm"
                      onClick={fetchPaymentRequests}
                      className="px-3"
                    >
                      <Users className="h-4 w-4" />
                    </Button>
                  </div>
                </div>

                {/* 装货日期筛选 */}
                <div className="space-y-2">
                  <Label htmlFor="loadingDate">装货日期</Label>
                  <Popover>
                    <PopoverTrigger asChild>
                      <Button
                        id="loadingDate"
                        variant="outline"
                        className={cn(
                          "w-full justify-start text-left font-normal",
                          !filters.loadingDate && "text-muted-foreground"
                        )}
                      >
                        <CalendarIcon className="mr-2 h-4 w-4" />
                        {filters.loadingDate ? format(filters.loadingDate, "yyyy-MM-dd", { locale: zhCN }) : "选择日期"}
                      </Button>
                    </PopoverTrigger>
                    <PopoverContent className="w-auto p-0" align="start">
                      <Calendar
                        mode="single"
                        selected={filters.loadingDate || undefined}
                        onSelect={(date) => handleFilterChange('loadingDate', date)}
                        initialFocus
                      />
                    </PopoverContent>
                  </Popover>
                </div>

                {/* 状态筛选 */}
                <div className="space-y-2">
                  <Label htmlFor="status">申请单状态</Label>
                  <select
                    id="status"
                    value={filters.status}
                    onChange={(e) => handleFilterChange('status', e.target.value)}
                    className="w-full px-3 py-2 border border-input bg-background rounded-md text-sm"
                  >
                    <option value="">全部状态</option>
                    <option value="Pending">待审批</option>
                    <option value="Approved">已审批</option>
                    <option value="Paid">已付款</option>
                  </select>
                </div>

                {/* 筛选器操作按钮 */}
                <div className="flex items-center justify-between pt-4 border-t">
                  <div className="flex items-center gap-2">
                    {hasActiveFilters && (
                      <Button variant="outline" size="sm" onClick={clearFilters}>
                        <X className="h-4 w-4 mr-1" />
                        清除
                      </Button>
                    )}
                    <span className="text-sm text-muted-foreground">
                      {hasActiveFilters ? '已应用筛选' : '未设置筛选'}
                    </span>
                  </div>
                  <Button onClick={fetchPaymentRequests} size="sm">
                    <Search className="h-4 w-4 mr-1" />
                    搜索
                  </Button>
                </div>
              </div>
            </CardContent>
          )}
        </MobileCard>

        {/* 申请单列表 */}
        <MobilePullToRefresh onRefresh={fetchPaymentRequests}>
          {loading ? (
            <div className="space-y-3">
              <MobileSkeletonLoader count={3} />
            </div>
          ) : requests.length === 0 ? (
            <MobileCard className="rounded-lg shadow-sm">
              <CardContent className="text-center py-12">
                <Banknote className="h-16 w-16 mx-auto mb-4 text-muted-foreground/40" />
                <p className="text-lg font-medium text-muted-foreground mb-2">暂无付款申请</p>
                <p className="text-sm text-muted-foreground">当前筛选条件下没有找到申请单</p>
              </CardContent>
            </MobileCard>
          ) : (
          <div className="space-y-3">
            {requests.map((req) => (
              <MobileCard 
                key={req.id}
                className="relative overflow-hidden transition-all duration-300 hover:shadow-xl active:scale-[0.98] rounded-2xl shadow-lg border-0 bg-gradient-to-br from-white via-white to-gray-50"
              >
                {/* 顶部状态条 */}
                <div className={cn(
                  "absolute top-0 left-0 right-0 h-1",
                  req.status === 'Pending' && "bg-gradient-to-r from-gray-400 to-gray-500",
                  req.status === 'Approved' && "bg-gradient-to-r from-blue-500 to-blue-600",
                  req.status === 'Paid' && "bg-gradient-to-r from-green-500 to-emerald-600"
                )} />
                
                <CardHeader className="pb-3 pt-4">
                  <div className="flex justify-between items-start">
                    <div className="flex-1 min-w-0">
                      <div className="text-xs text-gray-500 mb-1">申请单号</div>
                      <CardTitle className="text-base font-mono font-semibold mb-2">
                        {req.request_id}
                      </CardTitle>
                      <p className="text-xs text-gray-400 flex items-center gap-1">
                        🕐 {format(new Date(req.created_at), 'MM-dd HH:mm')}
                      </p>
                    </div>
                    <div className="flex flex-col items-end gap-2">
                      {getStatusBadge(req.status)}
                    </div>
                  </div>
                </CardHeader>
                <CardContent className="space-y-3">
                  {/* 关键信息卡片 */}
                  <div className="rounded-xl bg-gradient-to-br from-blue-50 to-purple-50 p-4 border border-blue-100/50">
                    {req.max_amount && (
                      <div className="mb-3">
                        <div className="text-xs text-gray-600 mb-1">申请金额</div>
                        <div className="text-2xl font-bold text-blue-600">
                          ¥{req.max_amount.toLocaleString()}
                        </div>
                      </div>
                    )}
                    <div className="flex items-center justify-between">
                      <span className="text-sm text-gray-600">运单数量</span>
                      <span className="text-lg font-semibold text-gray-900">{req.record_count ?? 0} 条</span>
                    </div>
                  </div>
                  
                  {/* ✅ 备注显示 */}
                  {req.notes && (
                    <div className="p-3 bg-amber-50 border border-amber-100 rounded-lg text-sm text-amber-800">
                      💬 {req.notes}
                    </div>
                  )}

                  {/* 操作按钮区 */}
                  <div className="grid grid-cols-2 gap-2 pt-2">
                    <Button 
                      variant="outline" 
                      size="sm" 
                      onClick={() => {
                        triggerHaptic('light');
                        handleViewDetails(req);
                      }}
                      className="h-11 text-base rounded-xl font-medium"
                    >
                      <Eye className="h-5 w-5 mr-1.5" />
                      详情
                    </Button>
                    
                    {/* 主要操作按钮 - 根据状态显示不同按钮，需要权限 */}
                    {hasButtonAccess('finance.pay_payment') && req.status === 'Approved' && (
                      <Button 
                        variant="default" 
                        size="sm" 
                        onClick={() => handlePayment(req)} 
                        disabled={exportingId === req.id}
                        className="h-11 text-base rounded-xl bg-gradient-to-r from-green-500 to-emerald-600 hover:from-green-600 hover:to-emerald-700 text-white shadow-md font-semibold"
                      >
                        <Banknote className="h-5 w-5 mr-1.5" />
                        付款
                      </Button>
                    )}

                    {hasButtonAccess('finance.approve_payment') && req.status === 'Pending' && (
                      <Button 
                        variant="default" 
                        size="sm" 
                        onClick={() => handleApproval(req)} 
                        disabled={exportingId === req.id}
                        className="h-11 text-base rounded-xl bg-gradient-to-r from-green-500 to-emerald-600 hover:from-green-600 hover:to-emerald-700 text-white shadow-md font-semibold"
                      >
                        <Send className="h-5 w-5 mr-1.5" />
                        审批
                      </Button>
                    )}
                    
                    {hasButtonAccess('finance.cancel_payment') && req.status === 'Paid' && (
                      <Button 
                        variant="outline" 
                        size="sm" 
                        onClick={() => handleCancelPayment(req)} 
                        disabled={exportingId === req.id}
                        className="h-11 text-base rounded-xl border-orange-200 text-orange-600 hover:bg-orange-50"
                      >
                        <RotateCcw className="h-5 w-5 mr-1.5" />
                        取消付款
                      </Button>
                    )}
                  </div>
                </CardContent>
              </MobileCard>
            ))}
          </div>
          )}
        </MobilePullToRefresh>

        {/* 详情对话框 */}
        <Dialog open={isModalOpen} onOpenChange={setIsModalOpen}>
          <DialogContent className="w-[95vw] max-w-4xl max-h-[90vh] overflow-y-auto">
            <DialogHeader>
              <DialogTitle>申请单详情: {selectedRequest?.request_id}</DialogTitle>
              <DialogDescription>
                此申请单包含以下 {selectedRequest?.record_count ?? 0} 条运单记录。
              </DialogDescription>
            </DialogHeader>
            
            {!modalContentLoading && partnerTotals.length > 0 && (
              <div className="p-3 border rounded-lg bg-muted/50 mb-4">
                <h4 className="mb-2 font-semibold text-sm">金额汇总 (按合作方)</h4>
                <div className="space-y-2">
                  {partnerTotals.map(pt => (
                    <div key={pt.partner_id} className="flex justify-between items-center text-sm">
                      <span className="text-muted-foreground">{pt.partner_name}:</span>
                      <span className="font-mono font-semibold text-primary">
                        {formatCurrency(pt.total_amount)}
                      </span>
                    </div>
                  ))}
                </div>
              </div>
            )}
            
            <div className="overflow-x-auto">
              {modalContentLoading ? (
                <div className="flex justify-center items-center h-32">
                  <Loader2 className="h-6 w-6 animate-spin" />
                </div>
              ) : (
                <Table>
                  <TableHeader>
                    <TableRow>
                      <TableHead className="text-xs">运单号</TableHead>
                      <TableHead className="text-xs">司机</TableHead>
                      <TableHead className="text-xs">车牌</TableHead>
                      <TableHead className="text-xs">装货地</TableHead>
                      <TableHead className="text-xs">卸货地</TableHead>
                      <TableHead className="text-xs">重量</TableHead>
                      <TableHead className="text-xs">应付</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {modalRecords.length > 0 ? modalRecords.map(r => (
                      <TableRow key={r.id}>
                        <TableCell className="text-xs font-mono">{r.auto_number}</TableCell>
                        <TableCell className="text-xs">{r.driver_name}</TableCell>
                        <TableCell className="text-xs">{r.license_plate || '-'}</TableCell>
                        <TableCell className="text-xs">{r.loading_location}</TableCell>
                        <TableCell className="text-xs">{r.unloading_location}</TableCell>
                        <TableCell className="text-xs">{r.loading_weight}</TableCell>
                        <TableCell className="text-xs">{formatCurrency(r.payable_amount || 0)}</TableCell>
                      </TableRow>
                    )) : (
                      <TableRow>
                        <TableCell colSpan={7} className="text-center text-sm text-muted-foreground">
                          没有找到记录
                        </TableCell>
                      </TableRow>
                    )}
                  </TableBody>
                </Table>
              )}
            </div>
          </DialogContent>
        </Dialog>

        {/* 移动端分页组件 */}
        {totalPages > 0 && (
          <MobileCard>
            <CardContent className="py-4">
              <div className="space-y-4">
                {/* 分页信息 */}
                <div className="text-center text-sm text-muted-foreground">
                  共 {totalCount} 条记录，第 {currentPage} / {totalPages} 页
                </div>

                {/* 每页显示数量选择 */}
                <div className="flex items-center justify-center gap-2">
                  <Label htmlFor="mobilePageSize" className="text-sm">每页显示</Label>
                  <select
                    id="mobilePageSize"
                    value={pageSize}
                    onChange={(e) => handlePageSizeChange(parseInt(e.target.value))}
                    className="px-2 py-1 border rounded text-sm"
                  >
                    <option value={10}>10</option>
                    <option value={20}>20</option>
                    <option value={30}>30</option>
                  </select>
                  <span className="text-sm text-muted-foreground">条</span>
                </div>

                {/* 分页按钮 - 优化触摸区域 */}
                <div className="flex items-center justify-center gap-2">
                  <Button
                    variant="outline"
                    size="sm"
                    onClick={() => {
                      triggerHaptic('light');
                      handlePageChange(currentPage - 1);
                    }}
                    disabled={currentPage <= 1}
                    className="min-h-[44px] min-w-[44px] p-0 text-lg"
                  >
                    ‹
                  </Button>

                  {/* 页码按钮 - 移动端只显示当前页附近的页码 */}
                  {currentPage > 1 && (
                    <Button
                      variant="outline"
                      size="sm"
                      onClick={() => {
                        triggerHaptic('light');
                        handlePageChange(currentPage - 1);
                      }}
                      className="min-h-[44px] min-w-[44px] p-0"
                    >
                      {currentPage - 1}
                    </Button>
                  )}

                  <Button
                    variant="default"
                    size="sm"
                    className="min-h-[44px] min-w-[44px] p-0 font-bold"
                  >
                    {currentPage}
                  </Button>

                  {currentPage < totalPages && (
                    <Button
                      variant="outline"
                      size="sm"
                      onClick={() => {
                        triggerHaptic('light');
                        handlePageChange(currentPage + 1);
                      }}
                      className="min-h-[44px] min-w-[44px] p-0"
                    >
                      {currentPage + 1}
                    </Button>
                  )}

                  <Button
                    variant="outline"
                    size="sm"
                    onClick={() => {
                      triggerHaptic('light');
                      handlePageChange(currentPage + 1);
                    }}
                    disabled={currentPage >= totalPages}
                    className="min-h-[44px] min-w-[44px] p-0 text-lg"
                  >
                    ›
                  </Button>
                </div>

                {/* 快速跳转 */}
                {totalPages > 3 && (
                  <div className="flex items-center justify-center gap-2">
                    <span className="text-sm text-muted-foreground">跳转到</span>
                    <Input
                      type="number"
                      value={currentPage}
                      onChange={(e) => {
                        const page = parseInt(e.target.value);
                        if (page >= 1 && page <= totalPages) {
                          setCurrentPage(page);
                        }
                      }}
                      className="w-16 h-8 text-center"
                      min="1"
                      max={totalPages}
                    />
                    <span className="text-sm text-muted-foreground">页</span>
                  </div>
                )}
              </div>
            </CardContent>
          </MobileCard>
        )}
      </div>

      {/* HTML预览对话框 - 兼容企业微信环境 */}
      <MobileHTMLPreviewDialog
        open={htmlPreviewDialog.open}
        onOpenChange={(open) => setHtmlPreviewDialog(prev => ({ ...prev, open }))}
        title={htmlPreviewDialog.title}
        htmlContent={htmlPreviewDialog.htmlContent}
      />
    </MobileLayout>
  );
}