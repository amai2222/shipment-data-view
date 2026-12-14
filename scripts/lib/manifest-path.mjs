/**
 * assets 清单文件的唯一事实源。
 *
 * 背景（2026-12-14 审计）：verify-build.js 写 `assets-manifest.json`，
 * 而 carry-over-assets.mjs 读 `asset-manifest.json`（少一个 s）。
 * 结果：线上永远不存在「读的那份」，回填旧 chunk 的功能自上线起从未生效，
 * 但两侧脚本都各自「成功」，没有任何报警。
 *
 * 修复方式：文件名只在这里定义一次，两侧脚本都从这里 import。
 * 任何一侧想改名，必须先改本文件，否则两边立刻指向同一字符串 —— 不会再静默漂移。
 */

/** dist 根目录、线上站点根目录下的清单文件名。 */
export const ASSETS_MANIFEST_FILENAME = 'assets-manifest.json';

/** 部署后对外暴露的完整 URL 路径（拼在站点 origin 后面）。 */
export const ASSETS_MANIFEST_URL_PATH = `/${ASSETS_MANIFEST_FILENAME}`;
