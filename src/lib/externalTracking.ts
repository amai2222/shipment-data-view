/**
 * logistics_records.external_tracking_numbers / other_platform_names 的归一化。
 *
 * external_tracking_numbers 在库里有三种历史形态：
 *   ["A|B"]                               用 | 分组的字符串数组
 *   [["A", "B"], ["C"]]                   二维数组（按平台分组）
 *   [{ trackingNumbers: ["A", "B"] }]     PlatformTracking 对象数组
 * 运单编辑弹窗的表单解析出来的是二维数组。比较"用户是否改动过"时必须先把两边归一化成同一种形状，
 * 否则只因存储形态不同就会被判成"有变化"。
 */

/** 归一化成"去掉首尾空白、去掉空项后的运单号一维数组"（保持原顺序） */
export function normalizeTrackingNumbers(value: unknown): string[] {
  const result: string[] = [];
  if (!Array.isArray(value)) return result;
  const push = (item: unknown) => {
    if (typeof item === 'string') {
      item.split('|').forEach((number) => {
        const trimmed = number.trim();
        if (trimmed) result.push(trimmed);
      });
    } else if (Array.isArray(item)) {
      item.forEach(push);
    } else if (item && typeof item === 'object' && Array.isArray((item as { trackingNumbers?: unknown }).trackingNumbers)) {
      (item as { trackingNumbers: unknown[] }).trackingNumbers.forEach(push);
    }
  };
  value.forEach(push);
  return result;
}

/** other_platform_names：只保留非空的字符串并去掉首尾空白（保持原顺序） */
export function normalizePlatformNames(value: unknown): string[] {
  if (!Array.isArray(value)) return [];
  return value
    .filter((name): name is string => typeof name === 'string')
    .map((name) => name.trim())
    .filter(Boolean);
}
