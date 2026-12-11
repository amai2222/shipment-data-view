// 文件路径: src/pages/ProjectsOverview.tsx
// 描述: [rz64l-Final-V3] 完整版。根据用户要求，重命名并美化了主标题和卡片，
//       优化了项目卡片中的单位显示，并增加了日期上下文信息。

import { useState, useMemo, Fragment, useEffect } from 'react';
import { useQuery } from '@tanstack/react-query';
import { Card, CardContent, CardHeader, CardTitle } from "@/components/ui/card";
import { Progress } from "@/components/ui/progress";
import { Button } from "@/components/ui/button";
import { Popover, PopoverContent, PopoverTrigger } from "@/components/ui/popover";
import { Select, SelectContent, SelectItem, SelectTrigger, SelectValue } from "@/components/ui/select";
import { useToast } from "@/hooks/use-toast";
import { supabase } from "@/integrations/supabase/client";
import { Loader2, TrendingUp, Wallet, Truck, Users, Calendar as CalendarIcon, Briefcase, BarChart2, ListChecks, PieChart, AlertTriangle, ChevronRight } from "lucide-react";
import { LineChart, Line, XAxis, YAxis, Tooltip, Legend, ResponsiveContainer, CartesianGrid, RadialBarChart, RadialBar, PolarAngleAxis } from 'recharts';
import { format } from 'date-fns';
import { cn } from '@/lib/utils';
import { useNavigate } from 'react-router-dom';
import { MultiSelectProjects, OptionType } from '@/components/ui/MultiSelectProjects';
import { Calendar as CalendarComponent } from "@/components/ui/calendar";
import { Table, TableBody, TableCell, TableHead, TableHeader, TableRow } from '@/components/ui/table';
import { PageHeader } from '@/components/PageHeader';

// --- 类型定义 (无修改) ---
interface ProjectDetails { id: string; name: string; partner_name: string; start_date: string; planned_total_tons: number; billing_type_id: number; }
interface DailyReport { trip_count: number; total_tonnage: number; driver_receivable: number; partner_payable: number; }
interface TrendData { date: string; receivable: number; }
interface DriverReportRow { driver_name: string; trip_count: number; total_tonnage: number; total_driver_receivable: number; }
interface ProjectDataPackage { 
  project_details: ProjectDetails; 
  daily_report: DailyReport; 
  summary_stats: SummaryStats; 
  seven_day_trend: TrendData[];
  driver_report_table: DriverReportRow[];
}
interface SummaryStats { total_trips: number; total_cost: number; avg_cost: number; total_tonnage: number; }
interface OverviewDashboardData { all_projects_data: ProjectDataPackage[]; global_seven_day_trend: TrendData[]; global_driver_report_table: DriverReportRow[]; global_summary: { total_projects: number; total_receivable: number; total_trips: number; } }

// --- 链路数据类型 (partner_chains / project_partners / partners) ---
// 注意：生成的 Database 类型里 partner_chains 尚未包含 owner_partner_id / owner_level，
// 因此这里的行类型单独定义，查询结果做一次显式断言。
interface ChainPartnerNode {
  level: number;
  partner_id: string;
  partners: { name: string; partner_type: string | null } | null;
}
interface PartnerChainRow {
  id: string;
  project_id: string;
  chain_name: string;
  is_default: boolean;
  owner_partner_id: string | null;
  owner_level: number | null;
  project_partners: ChainPartnerNode[] | null;
}
interface ChainLayer { level: number; name: string; }
interface ProjectChainDisplay {
  project_id: string;
  layers: ChainLayer[];
  owner_level: number | null;
  owner_name: string | null;
}
type ChainQueryResponse = { data: PartnerChainRow[] | null; error: { message?: string } | null };

// --- 辅助函数 (无修改) ---
const formatNumber = (val: number | null | undefined, unit: string = '') => `${(val || 0).toLocaleString(undefined, {maximumFractionDigits: 2})}${unit ? ' ' + unit : ''}`;

// --- 环形进度图组件 (无修改) ---
const CircularProgressChart = ({ value }: { value: number }) => {
  const data = [{ name: 'progress', value: value, fill: 'hsl(var(--primary))' }];
  return (
    <ResponsiveContainer width="100%" height={80}>
      <RadialBarChart cx="50%" cy="50%" innerRadius="60%" outerRadius="85%" barSize={8} data={data} startAngle={90} endAngle={-270}>
        <PolarAngleAxis type="number" domain={[0, 100]} angleAxisId={0} tick={false} />
        <RadialBar background={{ fill: 'hsl(var(--muted))' }} dataKey="value" cornerRadius={6} angleAxisId={0} />
        <text x="50%" y="50%" textAnchor="middle" dominantBaseline="middle" className="text-sm font-bold fill-primary">{`${value.toFixed(1)}%`}</text>
      </RadialBarChart>
    </ResponsiveContainer>
  );
};

// --- 项目链路数据：页面级查询一次，按 project_id 分组 ---
const EMPTY_CHAIN_MAP = new Map<string, ProjectChainDisplay>();

const useProjectChains = (): Map<string, ProjectChainDisplay> => {
  const { data } = useQuery({
    queryKey: ['project-partner-chains'],
    queryFn: async (): Promise<Map<string, ProjectChainDisplay>> => {
      // 生成类型里还没有 owner_partner_id / owner_level，这里显式断言查询结果
      const { data: chainRows, error: chainError } = await (supabase
        .from('partner_chains')
        .select('id, project_id, chain_name, is_default, owner_partner_id, owner_level, project_partners(level, partner_id, partners(name, partner_type))') as unknown as PromiseLike<ChainQueryResponse>);

      // 静默失败：链路行不渲染，不影响卡片其他内容
      if (chainError || !chainRows) {
        if (import.meta.env.DEV) console.warn('获取项目链路失败:', chainError?.message);
        return EMPTY_CHAIN_MAP;
      }

      // 同一项目只保留 is_default 的那条，没有默认则取第一条
      const selected = new Map<string, PartnerChainRow>();
      for (const chain of chainRows) {
        const prev = selected.get(chain.project_id);
        if (!prev || (chain.is_default && !prev.is_default)) {
          selected.set(chain.project_id, chain);
        }
      }

      // 归属方名称：链路表未内联 owner 关联，单独查一次 partners
      const ownerIds = Array.from(new Set(
        Array.from(selected.values())
          .map(c => c.owner_partner_id)
          .filter((id): id is string => !!id)
      ));
      const ownerNames = new Map<string, string>();
      if (ownerIds.length > 0) {
        const { data: ownerRows } = await supabase.from('partners').select('id, name').in('id', ownerIds);
        ownerRows?.forEach(p => ownerNames.set(p.id, p.name));
      }

      const result = new Map<string, ProjectChainDisplay>();
      for (const [projectId, chain] of selected) {
        const layers = [...(chain.project_partners ?? [])]
          .sort((a, b) => a.level - b.level)
          .map(p => ({ level: p.level, name: p.partners?.name ?? '' }))
          .filter(l => !!l.name);
        if (layers.length === 0) continue; // 无层级数据 → 整行不渲染
        result.set(projectId, {
          project_id: projectId,
          layers,
          owner_level: chain.owner_level ?? null,
          owner_name: chain.owner_partner_id ? ownerNames.get(chain.owner_partner_id) ?? null : null,
        });
      }
      return result;
    },
    staleTime: 5 * 60 * 1000,
    refetchOnWindowFocus: false,
    retry: 0,
  });
  return data ?? EMPTY_CHAIN_MAP;
};

// --- 卡片内的链路展示行（横向胶囊，可横向滚动） ---
const ProjectChainRow = ({ chain }: { chain: ProjectChainDisplay | undefined }) => {
  if (!chain || chain.layers.length === 0) return null;

  const items = chain.layers.map((layer, index) => ({
    key: `layer-${index}-${layer.level}`,
    name: layer.name,
    owner: false,
  }));

  // 归属方插到 owner_level - 1（索引从 0 开始，越界钳制）
  if (chain.owner_name && chain.owner_level !== null) {
    const insertAt = Math.min(Math.max(chain.owner_level - 1, 0), items.length);
    items.splice(insertAt, 0, { key: 'owner', name: chain.owner_name, owner: true });
  }

  return (
    <div className="overflow-x-auto whitespace-nowrap [scrollbar-width:none] [&::-webkit-scrollbar]:hidden">
      <div className="flex items-center gap-1">
        {items.map((item, index) => (
          <Fragment key={item.key}>
            {index > 0 && <ChevronRight className="h-3.5 w-3.5 shrink-0 text-muted-foreground" />}
            <span
              className={cn(
                'shrink-0 rounded-full px-2 py-0.5 text-[10px]',
                item.owner
                  ? 'border border-dashed border-primary bg-primary/5 text-primary'
                  : 'bg-muted text-foreground'
              )}
            >
              {item.name}
            </span>
          </Fragment>
        ))}
      </div>
    </div>
  );
};

// --- 单个项目卡片子组件 (★★★ 已修改 ★★★) ---
const ProjectSummaryCard = ({ projectData, chain, onClick }: { projectData: ProjectDataPackage, chain?: ProjectChainDisplay, onClick: () => void }) => {
  const { project_details, daily_report, summary_stats } = projectData;
  const unitConfig = useMemo(() => {
    const { billing_type_id, planned_total_tons } = project_details;
    const completed = billing_type_id === 2 ? summary_stats?.total_trips : summary_stats?.total_tonnage;
    return {
      progressUnit: billing_type_id === 2 ? '车' : (billing_type_id === 3 ? '立方' : (billing_type_id === 4 ? '件' : '吨')),
      progressCompleted: completed || 0,
      progressPlanned: planned_total_tons || 1,
    };
  }, [project_details, summary_stats]);
  const progressPercentage = (unitConfig.progressCompleted / unitConfig.progressPlanned) * 100;

  return (
    <Card onClick={onClick} className="shadow-md hover:shadow-xl hover:border-blue-500 transition-all duration-300 flex flex-col cursor-pointer">
      <CardHeader>
        <CardTitle className="text-lg text-blue-600 truncate">{project_details.name}</CardTitle>
        <p className="text-sm text-slate-500">{project_details.partner_name}</p>
      </CardHeader>
      <CardContent className="space-y-4 flex-grow">
        <div>
          <div className="flex justify-between text-sm text-slate-600 mb-2">
            {/* ★★★ 2. 去掉 "进度" 后的单位 ★★★ */}
            <span>进度</span>
            <span className="font-semibold">{progressPercentage.toFixed(1)}%</span>
          </div>
          <div className="flex items-center gap-4">
            <div className="flex-shrink-0">
              <CircularProgressChart value={progressPercentage} />
            </div>
            <div className="flex-grow">
              <Progress value={progressPercentage} />
              {/* ★★★ 2. 为进度条下方的数字加上单位 ★★★ */}
              <p className="text-xs text-right text-slate-500 mt-1">
                {formatNumber(unitConfig.progressCompleted, unitConfig.progressUnit)} / {formatNumber(unitConfig.progressPlanned, unitConfig.progressUnit)}
              </p>
            </div>
          </div>
        </div>
        <ProjectChainRow chain={chain} />
        <div className="border-t pt-4 grid grid-cols-2 gap-4 text-center">
          <div className="flex flex-col items-center">
            <p className="text-lg font-bold text-slate-800">{formatNumber(daily_report?.trip_count, '车')}</p>
            <p className="text-xs text-slate-500">当日车次</p>
            <p className="text-sm font-semibold text-slate-600 mt-1">{formatNumber(summary_stats?.total_trips, '车')}</p>
            <p className="text-xs text-slate-500">总车次</p>
          </div>
          <div className="flex flex-col items-center">
            <p className="text-lg font-bold text-green-600">{formatNumber(daily_report?.driver_receivable, '元')}</p>
            <p className="text-xs text-slate-500">当日应收</p>
            <p className="text-sm font-semibold text-green-700 mt-1">{formatNumber(summary_stats?.total_cost, '元')}</p>
            <p className="text-xs text-slate-500">总应收</p>
          </div>
        </div>
      </CardContent>
    </Card>
  );
};

// --- 主组件 (★★★ 性能优化版 ★★★) ---
export default function ProjectsOverview() {
  const { toast } = useToast();
  const navigate = useNavigate();
  const [reportDate, setReportDate] = useState<Date>(new Date());
  const [selectedProjectIds, setSelectedProjectIds] = useState<string[]>([]);
  const [statusFilter, setStatusFilter] = useState<string>('进行中'); // 默认显示进行中的项目

  // 优化：使用React Query缓存看板数据
  const { data: dashboardData, isLoading: loading, error, isError } = useQuery({
    queryKey: ['projects-overview', format(reportDate, 'yyyy-MM-dd'), selectedProjectIds, statusFilter],
    queryFn: async () => {
      let projectIds = selectedProjectIds;
      
      // 如果没有选择具体项目，根据状态筛选器获取项目
      if (projectIds.length === 0) {
        let query = supabase.from('projects').select('id');
        
        // 如果不是"全部状态"，则添加状态筛选
        if (statusFilter !== 'all') {
          query = query.eq('project_status', statusFilter);
        }
        
        const { data: filteredProjects, error: projectError } = await query;
        
        if (projectError) {
          console.error('获取项目列表失败:', projectError);
          throw projectError;
        }
        
        projectIds = filteredProjects?.map(p => p.id) || [];
      }
      
      const params = {
        p_report_date: format(reportDate, 'yyyy-MM-dd'),
        p_project_ids: projectIds.length > 0 ? projectIds : null
      };
      
      // 调试日志
      if (import.meta.env.DEV) {
        console.log('项目看板查询参数:', params);
      }
      
      const { data, error } = await supabase.rpc('get_all_projects_overview_data', params);
      
      // 调试日志
      if (import.meta.env.DEV) {
        console.log('RPC返回数据:', data);
        console.log('RPC错误:', error);
      }
      
      if (error) {
        console.error('RPC调用失败:', error);
        throw error;
      }
      
      if (!data) {
        console.warn('RPC返回空数据');
        return {
          all_projects_data: [],
          global_seven_day_trend: [],
          global_driver_report_table: [],
          global_summary: { total_projects: 0, total_receivable: 0, total_trips: 0 }
        } as OverviewDashboardData;
      }
      
      return data as unknown as OverviewDashboardData;
    },
    staleTime: 2 * 60 * 1000, // 2分钟缓存
    gcTime: 10 * 60 * 1000, // 10分钟保留（原 cacheTime 已废弃）
    refetchOnWindowFocus: false,
    retry: 1
  });

  // react-query v5 已移除 useQuery 的 onError 选项，查询失败时的提示改由 effect 处理
  useEffect(() => {
    if (error) {
      console.error('查询错误:', error);
      toast({ 
        title: "加载失败", 
        description: `加载看板数据失败: ${error.message || '未知错误'}`,
        variant: "destructive" 
      });
    }
  }, [error, toast]);

  // 链路数据：页面级只查一次，卡片按 project_id 取用
  const projectChains = useProjectChains();

  const projectOptions = useMemo((): OptionType[] => {
    if (!dashboardData?.all_projects_data) return [];
    return dashboardData.all_projects_data.map(p => ({ value: p.project_details.id, label: p.project_details.name }));
  }, [dashboardData?.all_projects_data]);

  const isFiltering = selectedProjectIds.length > 0;

  // 加载状态
  if (loading) {
    return (
      <div className="flex justify-center items-center h-screen">
        <Loader2 className="h-12 w-12 animate-spin text-blue-600" />
      </div>
    );
  }

  // 错误状态
  if (isError) {
    return (
      <div className="p-6 bg-slate-50 min-h-screen">
        <h1 className="text-3xl font-bold text-slate-800 mb-4">项目看板</h1>
        <Card className="border-red-200 bg-red-50">
          <CardContent className="p-6">
            <div className="flex items-center gap-3 mb-4">
              <AlertTriangle className="h-6 w-6 text-red-600" />
              <h3 className="text-lg font-semibold text-red-900">加载失败</h3>
            </div>
            <p className="text-red-700 mb-4">
              {error?.message || '无法加载看板数据，请检查数据库连接或联系管理员。'}
            </p>
            <Button onClick={() => window.location.reload()} variant="outline">
              刷新页面
            </Button>
          </CardContent>
        </Card>
      </div>
    );
  }

  // 空数据状态
  if (!dashboardData || !dashboardData.all_projects_data || dashboardData.all_projects_data.length === 0) {
    return (
      <div className="p-6 bg-slate-50 min-h-screen">
        <h1 className="text-3xl font-bold text-slate-800 mb-4">项目看板</h1>
        <Card>
          <CardContent className="p-12 text-center">
            <PieChart className="h-16 w-16 text-muted-foreground mx-auto mb-4" />
            <h3 className="text-xl font-semibold mb-2">暂无项目数据</h3>
            <p className="text-muted-foreground mb-4">
              {isFiltering ? '当前筛选条件下没有项目数据' : '系统中还没有运行中的项目'}
            </p>
            <Button onClick={() => navigate('/projects')}>
              前往项目管理
            </Button>
          </CardContent>
        </Card>
      </div>
    );
  }

  const { all_projects_data, global_seven_day_trend, global_driver_report_table, global_summary } = dashboardData;

  return (
    <div className="space-y-6 p-4 md:p-6">
      <PageHeader 
        title="项目看板" 
        description="项目运营数据综合分析"
        icon={PieChart}
        iconColor="text-purple-600"
      >
        <div className="flex flex-wrap gap-3">
          {/* 项目状态筛选器 */}
          <Select value={statusFilter} onValueChange={(value) => {
            setStatusFilter(value);
            setSelectedProjectIds([]); // 切换状态时清空项目选择
          }}>
            <SelectTrigger className="w-[180px]">
              <SelectValue placeholder="选择项目状态" />
            </SelectTrigger>
            <SelectContent>
              <SelectItem value="进行中">进行中</SelectItem>
              <SelectItem value="已完成">已完成</SelectItem>
              <SelectItem value="已暂停">已暂停</SelectItem>
              <SelectItem value="已取消">已取消</SelectItem>
              <SelectItem value="all">全部状态</SelectItem>
            </SelectContent>
          </Select>
          
          {/* 项目选择器 */}
          <MultiSelectProjects 
            options={projectOptions} 
            selected={selectedProjectIds} 
            onChange={(ids) => {
              setSelectedProjectIds(ids);
              if (ids.length > 0) {
                setStatusFilter('all'); // 选择具体项目时切换到全部状态
              }
            }} 
            className="w-[300px] lg:w-[400px]" 
          />
          
          {/* 日期选择器 */}
          <Popover>
            <PopoverTrigger asChild>
              <Button variant={"outline"} className={cn("w-[200px] justify-start text-left font-normal", !reportDate && "text-slate-500")}>
                <CalendarIcon className="mr-2 h-4 w-4" />
                {reportDate ? format(reportDate, "yyyy-MM-dd") : <span>选择日期</span>}
              </Button>
            </PopoverTrigger>
            <PopoverContent className="w-auto p-0">
              <CalendarComponent mode="single" selected={reportDate} onSelect={(date) => date && setReportDate(date)} initialFocus />
            </PopoverContent>
          </Popover>
        </div>
      </PageHeader>

      <div className="space-y-6">
        {/* ★★★ 1. 调整小卡片布局和颜色 ★★★ */}
        <div className="grid grid-cols-1 md:grid-cols-3 gap-6">
        <Card className="shadow-sm">
          <CardHeader className="pb-2">
            <CardTitle className="flex items-center text-sm font-medium text-slate-700">
              <Briefcase className="mr-2 h-4 w-4 text-slate-500"/>
              {isFiltering ? '已选项目' : (statusFilter === 'all' ? '全部项目' : `${statusFilter}项目`)}
            </CardTitle>
          </CardHeader>
          <CardContent><p className="text-2xl font-bold text-slate-800">{global_summary?.total_projects || 0}</p></CardContent>
        </Card>
        <Card className="shadow-sm">
          <CardHeader className="pb-2">
            <CardTitle className="flex items-center text-sm font-medium text-green-600">
              <Wallet className="mr-2 h-4 w-4"/>
              总垫付
            </CardTitle>
          </CardHeader>
          <CardContent><p className="text-2xl font-bold text-green-600">{formatNumber(global_summary?.total_receivable, '元')}</p></CardContent>
        </Card>
        <Card className="shadow-sm">
          <CardHeader className="pb-2">
            <CardTitle className="flex items-center text-sm font-medium text-indigo-600">
              <Truck className="mr-2 h-4 w-4"/>
              总车次
            </CardTitle>
          </CardHeader>
          <CardContent><p className="text-2xl font-bold text-indigo-600">{formatNumber(global_summary?.total_trips, '车')}</p></CardContent>
        </Card>
      </div>
      <div>
        {/* ★★★ 2. 章节标题增加日期并美化 ★★★ */}
        <h2 className="text-2xl font-bold text-slate-700 mb-4 flex items-center">
          <ListChecks className="mr-3 h-6 w-6" />
          <span>
            {isFiltering ? '已选项目详情' : 
             statusFilter === 'all' ? '全部项目概览' : 
             `${statusFilter}项目概览`}
          </span>
          <span className="text-base font-normal text-slate-500 ml-2">({format(reportDate, "yyyy-MM-dd")})</span>
        </h2>
        <div className="grid grid-cols-1 md:grid-cols-2 lg:grid-cols-3 xl:grid-cols-4 gap-6">
          {all_projects_data.map(projectData => (<ProjectSummaryCard key={projectData.project_details.id} projectData={projectData} chain={projectChains.get(projectData.project_details.id)} onClick={() => navigate(`/project/${projectData.project_details.id}`)} />))}
        </div>
        {all_projects_data.length === 0 && (<div className="text-center py-10 text-slate-500 bg-white rounded-lg shadow-sm">当前筛选条件下无项目数据。</div>)}
      </div>
      
      {all_projects_data.map(projectData => (
        <div key={`charts-${projectData.project_details.id}`} className="space-y-6">
          <h3 className="text-xl font-semibold text-slate-800">{projectData.project_details.name} - 详细数据</h3>
          <div className="grid grid-cols-1 lg:grid-cols-2 gap-6">
            <Card className="shadow-sm">
              <CardHeader>
                <CardTitle className="flex items-center text-teal-500">
                  <TrendingUp className="mr-2 h-5 w-5"/>
                  {projectData.project_details.name} 近7日应收趋势
                </CardTitle>
              </CardHeader>
              <CardContent className="h-[300px]">
                <ResponsiveContainer width="100%" height="100%">
                  <LineChart data={projectData.seven_day_trend || []} margin={{ top: 5, right: 30, left: 20, bottom: 5 }}>
                    <CartesianGrid strokeDasharray="3 3" />
                    <XAxis dataKey="date" />
                    <YAxis label={{ value: '元', angle: -90, position: 'insideLeft' }} />
                    <Tooltip formatter={(value: number) => [formatNumber(value, '元'), '应收']} />
                    <Legend />
                    <Line type="monotone" dataKey="receivable" name="应收" stroke="hsl(var(--primary))" strokeWidth={2} />
                  </LineChart>
                </ResponsiveContainer>
              </CardContent>
            </Card>
            
            <Card className="shadow-sm">
              <CardHeader>
                <CardTitle className="flex items-center text-purple-500">
                  <Users className="mr-2 h-5 w-5" />
                  <span>{projectData.project_details.name} 司机工作量</span>
                  <span className="text-sm font-normal text-slate-500 ml-2">({format(reportDate, "yyyy-MM-dd")})</span>
                </CardTitle>
              </CardHeader>
              <CardContent className="max-h-[300px] overflow-y-auto">
                <Table>
                  <TableHeader>
                    <TableRow>
                      <TableHead>司机姓名</TableHead>
                      <TableHead className="text-right">车次</TableHead>
                      <TableHead className="text-right">
                        {projectData.project_details.billing_type_id === 2 ? '车次' : 
                         projectData.project_details.billing_type_id === 3 ? '立方' : 
                         projectData.project_details.billing_type_id === 4 ? '件数' : '吨数'}
                      </TableHead>
                      <TableHead className="text-right">应收 (元)</TableHead>
                    </TableRow>
                  </TableHeader>
                  <TableBody>
                    {(projectData.driver_report_table || []).length > 0 ? (
                      projectData.driver_report_table.map((row) => (
                        <TableRow key={`${projectData.project_details.id}-${row.driver_name}`}>
                          <TableCell className="font-medium">{row.driver_name}</TableCell>
                          <TableCell className="text-right">{row.trip_count}</TableCell>
                           <TableCell className="text-right">
                             {projectData.project_details.billing_type_id === 2 ? 
                              row.trip_count : 
                              formatNumber(row.total_tonnage, projectData.project_details.billing_type_id === 3 ? '立方' : (projectData.project_details.billing_type_id === 4 ? '件' : '吨'))}
                           </TableCell>
                          <TableCell className="text-right text-green-600 font-semibold">{formatNumber(row.total_driver_receivable)}</TableCell>
                        </TableRow>
                      ))
                    ) : (
                      <TableRow>
                        <TableCell colSpan={4} className="h-24 text-center text-slate-500">该日无司机工作记录</TableCell>
                      </TableRow>
                    )}
                  </TableBody>
                </Table>
              </CardContent>
            </Card>
          </div>
        </div>
      ))}
      </div>
    </div>
  );
}
