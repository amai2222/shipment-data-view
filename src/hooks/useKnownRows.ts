import { useCallback, useRef } from 'react';

/**
 * 记住加载过的列表行。
 *
 * 页面的勾选集合（selectedIds）在翻页、改筛选后不会清空，但列表状态 `requests` 只保留当前页；
 * 批量操作时如果只在 `requests` 里找勾选的行，其它页勾选的会被悄悄丢掉。
 * 这里把每一页加载过的行按 id 存起来，批量操作按勾选 id 全量取行。
 */
export function useKnownRows<T extends { id: string }>() {
  const rowsRef = useRef(new Map<string, T>());

  /** 每次列表加载后调用一次 */
  const remember = useCallback((rows: T[]) => {
    for (const row of rows) {
      if (row?.id) rowsRef.current.set(row.id, row);
    }
  }, []);

  /** 按勾选的 id 取出所有已加载过的行（顺序与 id 顺序一致） */
  const pick = useCallback((ids: Iterable<string>): T[] => {
    const out: T[] = [];
    for (const id of ids) {
      const row = rowsRef.current.get(id);
      if (row) out.push(row);
    }
    return out;
  }, []);

  return { remember, pick };
}
