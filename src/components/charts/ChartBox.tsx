import { Suspense } from 'react';
import type { ReactNode } from 'react';
import { Skeleton } from '@/components/ui/skeleton';

/** 图表加载骨架，尺寸尽量与真实图表一致，避免布局跳动 */
export function ChartFallback({ height = 'h-[320px]' }: { height?: string }) {
  return (
    <div className={`w-full ${height} flex items-center justify-center`} aria-busy="true">
      <Skeleton className="w-full h-full rounded-lg" />
    </div>
  );
}

/** 包一层 Suspense，页面里不用重复写 fallback */
export function ChartBox({ children, height }: { children: ReactNode; height?: string }) {
  return <Suspense fallback={<ChartFallback height={height} />}>{children}</Suspense>;
}
