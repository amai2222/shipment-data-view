/**
 * PostgREST `.or()` 过滤串的工具。
 *
 * `.or()` 的参数是一段用逗号分隔的过滤语法，用户输入直接拼进去时，
 * 双引号、反斜杠、逗号、圆括号会被当成语法的一部分（可改写或追加过滤条件）。
 * 拼接前一律先用 escapeOrValue 把这些保留字符剔除。
 */

/** .or() 过滤串的保留字符：引号、反斜杠、逗号、圆括号 */
const OR_RESERVED_CHARS = /["\\,()]/g;

/** 剔除 .or() 过滤值里的保留字符并去掉首尾空白 */
export function escapeOrValue(value: string): string {
  return value.replace(OR_RESERVED_CHARS, '').trim();
}

/**
 * 生成"多个字段任一模糊匹配"的 .or() 过滤串，如：
 * buildIlikeOrFilter('京A', ['auto_number', 'license_plate'])
 *   → 'auto_number.ilike.%京A%,license_plate.ilike.%京A%'
 * columns 只能传代码里写死的列名。
 */
export function buildIlikeOrFilter(keyword: string, columns: readonly string[]): string {
  const safe = escapeOrValue(keyword);
  return columns.map((column) => column + '.ilike.%' + safe + '%').join(',');
}
