/**
 * 支付 / 发票模块 — 表查询客户端的最小类型定义
 *
 * 页面传入的 Supabase 客户端（严格类型或 relaxedSupabase）都能赋值给它，
 * 查询函数只用这几个链式方法，单元测试里可以注入一个 mock 链。
 */

export interface QueryChain extends PromiseLike<{ data: unknown; error: unknown }> {
  select(columns?: string): QueryChain;
  insert(values: unknown): QueryChain;
  update(values: Record<string, unknown>): QueryChain;
  delete(): QueryChain;
  eq(column: string, value: unknown): QueryChain;
  neq(column: string, value: unknown): QueryChain;
  in(column: string, values: readonly unknown[]): QueryChain;
  order(column: string, options?: { ascending?: boolean }): QueryChain;
  limit(count: number): QueryChain;
  single(): QueryChain;
  maybeSingle(): QueryChain;
}

export interface DbCapableClient {
  from(table: string): QueryChain;
}

export interface QueryResult<T> {
  data: T | null;
  error: unknown;
}

/** 把链式查询的结果归一成 { data | null, error | null } */
export async function runQuery<T>(chain: QueryChain): Promise<QueryResult<T>> {
  const { data, error } = await chain;
  return { data: (data ?? null) as T | null, error: error ?? null };
}
