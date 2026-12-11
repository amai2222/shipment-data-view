import { defineConfig } from 'vitest/config';
import path from 'path';

// 单元测试专用配置：只跑纯逻辑（services / utils），不加载 React 组件与真实 Supabase。
export default defineConfig({
  resolve: {
    alias: {
      '@': path.resolve(__dirname, './src'),
    },
  },
  test: {
    environment: 'node',
    include: ['src/**/*.test.ts'],
    reporters: ['default', 'json'],
    outputFile: { json: '.workbuddy/vitest-result.json' },
  },
});
