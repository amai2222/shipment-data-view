// 文件路径: src/pages/DataImportWithDuplicateCheck.tsx

// 1. 导入所有需要的工具和组件
import { useState, useEffect, useCallback, useRef } from "react";
import { Button } from "@/components/ui/button";
import { Card, CardContent, CardDescription, CardHeader, CardTitle } from "@/components/ui/card";
import { Label } from "@/components/ui/label";
import { Input } from "@/components/ui/input";
import { Download, FileUp, Loader2, ListChecks } from "lucide-react";
import { supabase } from "@/integrations/supabase/client";
import { useToast } from "@/hooks/use-toast";
import * as XLSX from 'xlsx';
import { format } from 'date-fns';
import { Project } from "@/types";
import { formatChinaDate, parseExcelDateToChina } from '../utils/dateUtils';
import { EnhancedImportDialog } from '@/pages/BusinessEntry/components/EnhancedImportDialog';
import { ImportPreviewResult, LogisticsRecord } from '@/pages/BusinessEntry/types';

// 使用统一的日期解析函数（已处理时区问题）
const parseExcelDate = parseExcelDateToChina;

// 2. 主组件定义
export default function DataImportWithDuplicateCheck() {
  // 3. 状态管理 (useState)
  const [projects, setProjects] = useState<Project[]>([]);
  const [isImporting, setIsImporting] = useState(false);
  
  // 重复检测相关状态
  const [importStep, setImportStep] = useState<'idle' | 'preprocessing' | 'preview' | 'confirmation' | 'processing'>('idle');
  const [importPreview, setImportPreview] = useState<ImportPreviewResult | null>(null);
  const [approvedDuplicates, setApprovedDuplicates] = useState<Set<number>>(new Set());
  const [duplicateActions, setDuplicateActions] = useState<Map<number, {action: 'create' | 'update'}>>(new Map());
  const [importLogs, setImportLogs] = useState<string[]>([]);
  const importLogRef = useRef<HTMLDivElement>(null);
  const { toast } = useToast();

  // 4. 数据加载逻辑 (useCallback & useEffect)
  // 页面加载时，获取所有项目信息，用于后续的数据匹配
  const loadInitialOptions = useCallback(async () => {
    try {
      const { data: projectsData, error: projectsError } = await supabase
        .from('projects')
        .select('*')
        .order('name');

      if (projectsError) {
        console.error('加载项目数据失败:', projectsError);
        return;
      }

      setProjects(
        (projectsData || []).map(p => ({
          id: p.id,
          name: p.name,
          startDate: p.start_date,
          endDate: p.end_date,
          manager: '',
          loadingAddress: p.loading_address || '',
          unloadingAddress: p.unloading_address || '',
          autoCode: p.auto_code,
          financeManager: p.finance_manager || '',
          projectStatus: p.project_status,
          cargoType: p.cargo_type,
          effectiveQuantityType: p.effective_quantity_type,
          createdAt: p.created_at
        }))
      );
    } catch (error) {
      console.error('加载初始数据时出错:', error);
    }
  }, []);

  useEffect(() => {
    loadInitialOptions();
  }, [loadInitialOptions]);

  // 5. 处理函数定义
  // 下载Excel模板文件
  const handleTemplateDownload = () => {
    const wb = XLSX.utils.book_new();
    const ws = XLSX.utils.aoa_to_sheet([
      // 表头 - 标明必填和可选字段（8个必填字段用于验重）
      ['项目名称*', '合作链路(可选)', '司机姓名*', '车牌号*', '司机电话(可选)', '装货地点*', '卸货地点*', '装货日期*', '卸货日期(可选)', '装货数量*', '卸货数量(可选)', '运费金额(可选)', '额外费用(可选)', '运输类型(可选)', '备注(可选)', '其他平台名称(可选)', '其他平台运单号(可选)'],
      // 字段说明行
      ['必填(验重)', '可选', '必填(验重)', '必填(验重)', '可选', '必填(验重)', '必填(验重)', '必填(验重)', '可选', '必填(验重)', '可选', '可选', '可选', '可选(默认:实际运输)', '可选', '可选', '可选'],
      // 计费类型说明行
      ['', '', '', '', '', '', '', '', '', '根据合作链路计费类型动态显示: 重量(吨)/发车次数/体积(立方)', '根据合作链路计费类型动态显示: 重量(吨)/发车次数/体积(立方)', '', '', '', '', '', '', ''],
      // 示例数据（包含8个必填字段，展示多种日期格式）
      ['示例项目A', '默认链路', '张三', '京A12345', '13800138000', '北京仓库', '上海仓库', '2025-01-15', '2025-01-16', '10.5', '10.2', '5000', '200', '实际运输', '正常运输', '平台A,平台B', '运单1|运单2,运单3'],
      ['示例项目B', '', '李四', '沪B67890', '13900139000', '上海仓库', '广州仓库', '5月20日', '', '15.0', '14.8', '8000', '300', '实际运输', '加急运输', '平台C', '运单4|运单5|运单6'],
      ['示例项目C', '特殊链路', '王五', '粤C11111', '13700137000', '广州仓库', '深圳仓库', '2025年12月25日', '2025年12月26日', '8.0', '7.9', '4000', '100', '实际运输', '标准运输', '', ''],
      ['示例项目D', '默认链路', '赵六', '京D22222', '13600136000', '北京仓库', '天津仓库', '3/15', '3/16', '12.0', '11.8', '6000', '250', '实际运输', '混合运输', '平台A,平台B,平台C', '运单7,运单8|运单9,运单10|运单11']
    ]);
    
    // 设置列宽
    const colWidths = [
      { wch: 18 }, // 项目名称*
      { wch: 15 }, // 合作链路(可选)
      { wch: 12 }, // 司机姓名*
      { wch: 15 }, // 车牌号(可选)
      { wch: 18 }, // 司机电话(可选)
      { wch: 18 }, // 装货地点*
      { wch: 18 }, // 卸货地点*
      { wch: 15 }, // 装货日期*
      { wch: 18 }, // 卸货日期(可选)
      { wch: 15 }, // 装货数量(可选)
      { wch: 15 }, // 卸货数量(可选)
      { wch: 15 }, // 运费金额(可选)
      { wch: 15 }, // 额外费用(可选)
      { wch: 18 }, // 运输类型(可选)
      { wch: 18 }, // 备注(可选)
      { wch: 25 }, // 其他平台名称(可选)
      { wch: 30 }  // 其他平台运单号(可选)
    ];
    ws['!cols'] = colWidths;
    
    XLSX.utils.book_append_sheet(wb, ws, "运单导入模板");
    XLSX.writeFile(wb, "运单导入模板.xlsx");
  };

  // 获取导入预览（包含重复检测）
  const getImportPreview = async (validRows: Record<string, unknown>[]) => {
    setImportStep('preview');
    try {
       const recordsToPreview = validRows.map(rowData => {
         // 辅助函数：安全获取字符串值
         const getString = (key: string, ...altKeys: string[]): string => {
           const keys = [key, ...altKeys];
           for (const k of keys) {
             const value = rowData[k];
             if (value !== undefined && value !== null) {
               return String(value);
             }
           }
           return '';
         };

         // 使用模糊匹配，兼容各种字段名
         const parsedLoadingWeight = parseFloat(
           getString('装货数量', '装货数量*', '装货重量', '装载量')
         );
         const parsedUnloadingWeight = parseFloat(
           getString('卸货数量', '卸货数量(可选)', '卸货重量', '卸货重量(可选)')
         );
        const parsedCurrentCost = parseFloat(
          getString('运费金额', '运费金额(可选)', '运费', '当前费用')
        );
        const parsedExtraCost = parseFloat(
          getString('额外费用', '额外费用(可选)', '额外', '附加费')
        );

        // 处理其他平台名称和外部运单号
        let externalTrackingNumbers = null;
        let otherPlatformNames = null;
        
        if (rowData['其他平台名称'] || rowData['其他平台运单号']) {
          const platformNames = rowData['其他平台名称']?.toString().split(',').map((name: string) => name.trim()).filter((name: string) => name) || [];
          const platformTrackingGroups = rowData['其他平台运单号']?.toString().split(',').map((group: string) => group.trim()).filter((group: string) => group) || [];
          
          // 处理外部运单号（JSONB格式）
          const trackingNumbers = [];
          for (let i = 0; i < platformNames.length; i++) {
            const platformName = platformNames[i];
            const trackingGroup = platformTrackingGroups[i] || '';
            const trackingNumbersList = trackingGroup ? trackingGroup.split('|').map((tn: string) => tn.trim()).filter((tn: string) => tn) : [];
            
            if (platformName && trackingNumbersList.length > 0) {
              trackingNumbersList.forEach(trackingNumber => {
                trackingNumbers.push({
                  platform: platformName,
                  tracking_number: trackingNumber,
                  status: 'pending',
                  created_at: new Date().toISOString()
                });
              });
            }
          }
          
          if (trackingNumbers.length > 0) {
            externalTrackingNumbers = trackingNumbers;
          }
          
          // 处理其他平台名称（TEXT[]格式）
          if (platformNames.length > 0) {
            otherPlatformNames = platformNames;
          }
        }

        // 辅助函数：安全获取并trim字符串
        const getTrimmedString = (key: string, ...altKeys: string[]): string | null => {
          const keys = [key, ...altKeys];
          for (const k of keys) {
            const value = rowData[k];
            if (value !== undefined && value !== null) {
              const str = String(value).trim();
              return str || null;
            }
          }
          return null;
        };

        return {
          project_name: getTrimmedString('项目名称') || '',
          chain_name: getTrimmedString('合作链路'),
          driver_name: getTrimmedString('司机姓名') || '',
          license_plate: getTrimmedString('车牌号'),
          driver_phone: getTrimmedString('司机电话'),
          loading_location: getTrimmedString('装货地点') || '',
          unloading_location: getTrimmedString('卸货地点') || '',
          loading_date: (rowData.loading_date_parsed as string) || '',
          unloading_date: (rowData.unloading_date_parsed as string) || null,
          loading_weight: !isNaN(parsedLoadingWeight) ? parsedLoadingWeight.toString() : null,
          unloading_weight: !isNaN(parsedUnloadingWeight) ? parsedUnloadingWeight.toString() : null,
          current_cost: !isNaN(parsedCurrentCost) ? parsedCurrentCost.toString() : '0',
          extra_cost: !isNaN(parsedExtraCost) ? parsedExtraCost.toString() : '0',
          transport_type: getTrimmedString('运输类型', '运输类型(可选)', '类型') || '实际运输',
          cargo_type: getTrimmedString('货物类型', '货类', '货物'),
          remarks: getTrimmedString('备注', '备注(可选)', '说明', '注释'),
          external_tracking_numbers: externalTrackingNumbers,
          other_platform_names: otherPlatformNames
        };
      });

      const { data: previewResult, error } = await supabase.rpc('preview_import_with_duplicates_check', { 
        p_records: recordsToPreview 
      });
      
      if (error) throw error;

      if (previewResult && typeof previewResult === 'object' && !Array.isArray(previewResult)) {
        setImportPreview(previewResult);
      } else {
        throw new Error('预览数据格式错误');
      }
      
      setApprovedDuplicates(new Set());
      setImportStep('confirmation');
    } catch (error: unknown) {
      const errorMessage = error instanceof Error ? error.message : '预览失败';
      toast({ title: "预览失败", description: errorMessage, variant: "destructive" });
      setImportStep('idle');
    }
  };

  // 处理Excel文件导入 - 先预览再导入
  const handleExcelImport = async (event: React.ChangeEvent<HTMLInputElement>) => {
    const file = event.target.files?.[0];
    if (!file) return;

    setIsImporting(true);
    const reader = new FileReader();
    reader.onload = async (e) => {
        try {
            const data = e.target?.result;
            const workbook = XLSX.read(data, { 
                type: 'array', 
                cellDates: true,
                cellNF: false,
                cellText: false,
                dateNF: 'yyyy/m/d'
            });
            const sheetName = workbook.SheetNames[0];
            const worksheet = workbook.Sheets[sheetName];
            const jsonData = XLSX.utils.sheet_to_json(worksheet);
            
            // 调试：显示Excel解析的原始数据
            console.log('Excel解析的原始数据:', jsonData.slice(0, 3)); // 只显示前3行用于调试

            // 处理日期和验证数据（验证8个必填字段）
            const validRows = jsonData.filter((rowData: Record<string, unknown>, index: number) => {
                // 辅助函数：安全获取并trim字符串
                const getTrimmedString = (key: string): string | null => {
                  const value = rowData[key];
                  if (value !== undefined && value !== null) {
                    const str = String(value).trim();
                    return str || null;
                  }
                  return null;
                };

                const projectName = getTrimmedString('项目名称');
                const driverName = getTrimmedString('司机姓名');
                const licensePlate = getTrimmedString('车牌号');
                const loadingLocation = getTrimmedString('装货地点');
                const unloadingLocation = getTrimmedString('卸货地点');
                const loadingDateRaw = rowData['装货日期'];
                const loadingWeight = rowData['装货数量'];

                // 验证8个必填字段
                if (!projectName || !driverName || !licensePlate || !loadingLocation || 
                    !unloadingLocation || !loadingDateRaw || !loadingWeight) {
                    console.warn(`第${index + 1}行缺少必填字段:`, {
                        projectName: !!projectName,
                        driverName: !!driverName,
                        licensePlate: !!licensePlate,
                        loadingLocation: !!loadingLocation,
                        unloadingLocation: !!unloadingLocation,
                        loadingDateRaw: !!loadingDateRaw,
                        loadingWeight: !!loadingWeight
                    });
                    return false;
                }

                // 增强的日期处理 - 支持多种Excel日期格式
                try {
                    console.log(`第${index + 1}行日期解析:`, {
                        original: loadingDateRaw,
                        type: typeof loadingDateRaw,
                        value: loadingDateRaw
                    });
                    
                    rowData.loading_date_parsed = parseExcelDate(loadingDateRaw);
                    rowData.unloading_date_parsed = rowData['卸货日期'] 
                        ? parseExcelDate(rowData['卸货日期'])
                        : rowData.loading_date_parsed;
                        
                    console.log(`第${index + 1}行日期解析成功:`, {
                        loading_date_parsed: rowData.loading_date_parsed,
                        unloading_date_parsed: rowData.unloading_date_parsed
                    });
                } catch (error) {
                    console.error(`第${index + 1}行日期解析错误:`, error, '原始值:', loadingDateRaw);
                    return false;
                }

                return true;
            });

            if (validRows.length === 0) {
                const totalRows = jsonData.length;
                const errorMessage = totalRows === 0 
                    ? "文件中没有找到任何数据行"
                    : `文件中没有找到任何包含有效"装货日期"的行。总共${totalRows}行数据，请检查Excel文件格式。`;
                toast({ title: "文件格式错误", description: errorMessage, variant: "destructive" });
                return;
            }

            // 获取导入预览
            await getImportPreview(validRows as Record<string, unknown>[]);

        } catch (error: unknown) {
            const errorMessage = error instanceof Error ? error.message : '文件处理错误';
            console.error("文件处理错误:", errorMessage);
            toast({ title: "错误", description: `文件处理失败: ${errorMessage}`, variant: "destructive" });
        } finally {
            setIsImporting(false);
            event.target.value = '';
        }
    };
    reader.readAsArrayBuffer(file);
  };

  // 执行最终导入
  const executeFinalImport = async () => {
    if (!importPreview) return;
    setImportStep('processing');
    setImportLogs([]);
    
    const addLog = (message: string) => setImportLogs(prev => [
      ...prev, 
      `[${new Date().toLocaleTimeString('zh-CN', { hour12: false })}] ${message}`
    ]);
    
    const finalRecordsToImport: LogisticsRecord[] = [
      ...importPreview.new_records.map((item) => item.record),
      ...importPreview.duplicate_records
        .filter((_, index: number) => approvedDuplicates.has(index))
        .map((item) => item.record)
    ];

    if (finalRecordsToImport.length === 0) {
      toast({ title: "操作完成", description: "没有选中任何需要导入的记录。" });
      setImportStep('confirmation');
      return;
    }

    addLog(`准备导入 ${finalRecordsToImport.length} 条记录...`);
    addLog(`其中新记录 ${importPreview.new_records.length} 条，强制导入重复记录 ${approvedDuplicates.size} 条`);

    try {
      const { data: result, error } = await supabase.rpc('batch_import_logistics_records_1208', {
        p_records: finalRecordsToImport
      });

      if (error) throw error;

      const successCount = result?.success_count || 0;
      const errorCount = result?.error_count || 0;

      addLog(`导入完成！成功: ${successCount} 条，失败: ${errorCount} 条`);

      if (successCount > 0) {
        toast({ 
          title: "导入成功", 
          description: `成功导入 ${successCount} 条运单记录${errorCount > 0 ? `，${errorCount} 条记录导入失败` : ''}` 
        });
      } else {
        toast({ 
          title: "导入失败", 
          description: `所有 ${errorCount} 条记录导入失败` 
        });
      }

      setImportStep('confirmation');
    } catch (error: unknown) {
      const errorMessage = error instanceof Error ? error.message : '导入失败';
      addLog(`导入失败: ${errorMessage}`);
      toast({ title: "导入失败", description: errorMessage, variant: "destructive" });
      setImportStep('confirmation');
    }
  };

  // 关闭导入对话框
  const closeImportModal = () => {
    setImportStep('idle');
    setImportPreview(null);
    setApprovedDuplicates(new Set());
    setDuplicateActions(new Map());
    setImportLogs([]);
  };

  // 6. 渲染UI (return)
  return (
    <div className="container mx-auto p-4 sm:p-6 lg:p-8">
      <div className="mx-auto max-w-2xl">
        <Card className="shadow-lg">
          <CardHeader className="text-center">
            <CardTitle className="text-2xl font-bold">批量导入运单数据</CardTitle>
            <CardDescription>
              请先下载模板文件，按照格式填写后，选择Excel文件进行批量导入。
            </CardDescription>
          </CardHeader>
          <CardContent className="space-y-6">
            <div className="p-4 border-l-4 border-yellow-400 bg-yellow-50 text-yellow-800 rounded-md">
              <h4 className="font-semibold">重要提示</h4>
              <ul className="list-disc pl-5 mt-2 text-sm space-y-1">
                <li>系统会<strong>自动检测重复数据</strong>，您可以选择跳过或覆盖重复记录。</li>
                <li>重复判断基于：项目名称、合作链路、司机姓名、车牌号、装货地点、装货日期、装货重量。</li>
                <li>请确保Excel中的<strong>项目名称</strong>与系统中已有的项目名称完全一致。</li>
                <li>如果司机或地点不存在，系统将<strong>自动为您创建</strong>并关联到对应的项目中。</li>
                <li>新版本使用<strong>批量处理</strong>，导入速度更快，自动生成运单编号。</li>
              </ul>
            </div>

            <div className="grid gap-4">
              <div className="flex items-center justify-between p-4 border rounded-lg">
                <div className="flex items-center space-x-3">
                  <Download className="h-8 w-8 text-blue-600" />
                  <div>
                    <h3 className="font-semibold">下载导入模板</h3>
                    <p className="text-sm text-muted-foreground">包含示例数据和填写说明</p>
                  </div>
                </div>
                <Button onClick={handleTemplateDownload} variant="outline">
                  <Download className="h-4 w-4 mr-2" />
                  下载模板
                </Button>
              </div>

              <div className="flex items-center justify-between p-4 border rounded-lg">
                <div className="flex items-center space-x-3">
                  <FileUp className="h-8 w-8 text-green-600" />
                  <div>
                    <h3 className="font-semibold">选择Excel文件</h3>
                    <p className="text-sm text-muted-foreground">支持.xlsx和.xls格式</p>
                  </div>
                </div>
                <div className="flex items-center space-x-2">
                  <Input
                    type="file"
                    accept=".xlsx,.xls"
                    onChange={handleExcelImport}
                    disabled={isImporting}
                    className="hidden"
                    id="file-upload"
                  />
                  <Label htmlFor="file-upload" className="cursor-pointer">
                    <Button asChild disabled={isImporting}>
                      <span>
                        {isImporting ? (
                          <>
                            <Loader2 className="h-4 w-4 mr-2 animate-spin" />
                            处理中...
                          </>
                        ) : (
                          <>
                            <FileUp className="h-4 w-4 mr-2" />
                            选择文件
                          </>
                        )}
                      </span>
                    </Button>
                  </Label>
                </div>
              </div>
            </div>

             <div className="p-4 border-l-4 border-blue-400 bg-blue-50 text-blue-800 rounded-md">
               <h4 className="font-semibold">导入流程说明</h4>
               <ol className="list-decimal pl-5 mt-2 text-sm space-y-1">
                 <li><strong>下载模板</strong>：点击"下载模板"按钮获取Excel模板文件</li>
                 <li><strong>填写数据</strong>：按照模板格式填写运单信息，特别注意平台运单信息的格式</li>
                 <li><strong>选择文件</strong>：点击"选择文件"按钮上传填写好的Excel文件</li>
                 <li><strong>预览确认</strong>：系统会显示重复数据检测结果，您可以选择跳过或覆盖重复记录</li>
                 <li><strong>执行导入</strong>：确认后系统开始批量导入数据</li>
                 <li><strong>查看结果</strong>：导入完成后查看成功和失败的统计信息</li>
               </ol>
             </div>

             <div className="p-4 border rounded-md">
               <h4 className="font-semibold flex items-center"><ListChecks className="mr-2 h-4 w-4"/>字段填写说明</h4>
               <div className="grid grid-cols-1 md:grid-cols-2 gap-4 mt-3">
                 <div>
                   <h5 className="font-medium text-red-600 mb-2">必填字段 (*)</h5>
                   <ul className="list-disc pl-5 text-sm text-muted-foreground space-y-1">
                     <li><strong>项目名称</strong>：必须与系统中已有的项目名称完全一致</li>
                     <li><strong>司机姓名</strong>：如果系统中不存在，将自动创建新司机</li>
                     <li><strong>装货地点</strong>：如果系统中不存在，将自动创建新地点</li>
                     <li><strong>卸货地点</strong>：如果系统中不存在，将自动创建新地点</li>
                     <li><strong>装货日期</strong>：支持多种格式，如 2025-01-21、5月20日、2025年5月20日、3/15 等</li>
                   </ul>
                 </div>
                 <div>
                   <h5 className="font-medium text-green-600 mb-2">可选字段</h5>
                   <ul className="list-disc pl-5 text-sm text-muted-foreground space-y-1">
                     <li><strong>合作链路</strong>：留空则使用默认链路</li>
                     <li><strong>车牌号/司机电话</strong>：用于司机信息完善</li>
                     <li><strong>卸货日期</strong>：留空则使用装货日期</li>
                     <li><strong>数量/费用</strong>：根据合作链路的计费类型，数量字段会动态显示为"重量(吨)"、"发车次数"或"体积(立方)"</li>
                     <li><strong>运输类型</strong>：留空则默认为"实际运输"</li>
                     <li><strong>其他平台信息</strong>：按格式填写平台名称和运单号</li>
                   </ul>
                 </div>
               </div>
             </div>
          </CardContent>
        </Card>
      </div>

      {/* 导入对话框 */}
      <EnhancedImportDialog
        isOpen={importStep !== 'idle'}
        onClose={closeImportModal}
        importStep={importStep}
        importPreview={importPreview}
        approvedDuplicates={approvedDuplicates}
        setApprovedDuplicates={setApprovedDuplicates}
        duplicateActions={duplicateActions}
        setDuplicateActions={setDuplicateActions}
        importLogs={importLogs}
        importLogRef={importLogRef}
        onExecuteImport={executeFinalImport}
      />
    </div>
  );
}
