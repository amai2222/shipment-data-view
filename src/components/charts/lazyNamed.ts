import { lazy } from 'react';
import type { ComponentType, LazyExoticComponent } from 'react';

/**
 * 图表二级懒加载工厂（P0-PERF-1）
 *
 * 背景：路由级 React.lazy 只保证「页面」不进首屏；如果页面模块顶层静态
 * `import ... from 'recharts'`，recharts + victory-vendor + d3-* 依然会出现在
 * 页面 chunk 的静态 import 图里，被 Vite 的 modulepreload 提前拉取。
 *
 * 用法：const ContractReports = lazyNamed(() => import('@/components/contracts/ContractReports'), 'ContractReports');
 * 配合 <ChartBox> 使用（见 ./ChartBox）。
 */
export function lazyNamed<T extends ComponentType<Record<string, unknown>>>(
  loader: () => Promise<Record<string, T>>,
  exportName: string,
): LazyExoticComponent<T> {
  return lazy(async () => {
    const mod = await loader();
    return { default: mod[exportName] as T };
  });
}
