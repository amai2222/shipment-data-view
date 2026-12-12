import { createRoot } from 'react-dom/client'
import App from './App.tsx'
import './index.css'
import { setupResourceLoadMonitor } from './utils/resourceLoader'
import { tryRecoverFromChunkError, markAppLoadedOk } from './utils/chunkRecovery'
import { consumeEntryHandoff } from './lib/entryHandoffRuntime'

// ✅ 启动资源加载监控（自动记录错误到数据库）
setupResourceLoadMonitor();

// 🔧 Vite 5 动态导入预加载失败：部署更新后旧 hash 被删除时最先触发，
// 比 React 的 ErrorBoundary 更早，能抢在页面渲染出错误界面前自动恢复。
window.addEventListener('vite:preloadError', (event) => {
  event.preventDefault();
  tryRecoverFromChunkError(
    (event as unknown as { payload?: unknown }).payload ?? 'failed to fetch dynamically imported module',
  );
});

// 全局错误处理器 - 忽略非关键错误
window.addEventListener('error', (event) => {
  const errorMessage = event.error?.message || event.message || '';
  const errorSource = event.filename || '';
  
  // 忽略浏览器扩展导致的错误
  const ignoredErrors = [
    'A listener indicated an asynchronous response by returning true, but the message channel closed',
    'chrome-extension://',
    'moz-extension://',
    'safari-extension://',
    'ERR_ADDRESS_INVALID', // Cloudflare Insights加载失败（非关键）
    'net::ERR_ADDRESS_INVALID',
    'cloudflareinsights',
    'beacon.min.js',
    'static.cloudflareinsights.com',
    'Content Security Policy',
    'violates the following Content Security Policy directive',
    'Executing inline script violates',
    'Either the \'unsafe-inline\' keyword',
    'The action has been blocked',
    'tab.js', // 浏览器扩展脚本
    'wasm-unsafe-eval',
    'inline-speculation-rules',
    // Supabase相关错误（表不存在或查询失败，已有错误处理）
    'fleet manager projects',
    'internal driver vehicle change',
    'supabase.co/rest/v1/',
    'user_profiles', // 修复后的表名错误（已修复，但保留过滤避免历史错误）
    '400 (Bad Request)',
    '404 (Not Found)'
  ];
  
  // 检查是否是应该忽略的错误
  const shouldIgnore = ignoredErrors.some(pattern => 
    errorMessage.includes(pattern) || errorSource.includes(pattern)
  );
  
  if (shouldIgnore) {
    // 静默忽略，不输出到控制台
    event.preventDefault();
    return;
  }
  
  // 特殊处理 toLocaleString 错误
  if (event.error?.message?.includes('toLocaleString')) {
    console.warn('toLocaleString error detected - this should be fixed in the code');
    return;
  }
  
  // 其他错误正常处理
  console.error('Global error caught:', event.error);
});

window.addEventListener('unhandledrejection', (event) => {
  // 🔧 优先处理 chunk 加载失败（部署更新后旧 hash 被删除）：
  // 必须在下面的忽略列表之前判断，否则会被 '404 (Not Found)' 等规则吞掉。
  if (tryRecoverFromChunkError(event.reason)) {
    event.preventDefault();
    return;
  }

  const reason = event.reason?.message || event.reason?.toString() || '';
  
  // 忽略浏览器扩展导致的Promise拒绝
  const ignoredRejections = [
    'A listener indicated an asynchronous response',
    'message channel closed',
    'chrome-extension://',
    'moz-extension://',
    'safari-extension://',
    'ERR_ADDRESS_INVALID',
    'net::ERR_ADDRESS_INVALID',
    'cloudflareinsights',
    'beacon.min.js',
    'static.cloudflareinsights.com',
    'Content Security Policy',
    'violates the following Content Security Policy directive',
    'Executing inline script violates',
    'Either the \'unsafe-inline\' keyword',
    'The action has been blocked',
    'tab.js', // 浏览器扩展脚本
    'wasm-unsafe-eval',
    'inline-speculation-rules',
    // Supabase相关错误（表不存在或查询失败，已有错误处理）
    'fleet manager projects',
    'internal driver vehicle change',
    'supabase.co/rest/v1/',
    'user_profiles', // 修复后的表名错误（已修复，但保留过滤避免历史错误）
    '400 (Bad Request)',
    '404 (Not Found)'
  ];
  
  const shouldIgnore = ignoredRejections.some(pattern => 
    reason.includes(pattern)
  );
  
  if (shouldIgnore) {
    // 静默忽略
    event.preventDefault();
    return;
  }
  
  // 其他错误正常处理
  console.error('Unhandled promise rejection:', event.reason);
});

function renderApp() {
  createRoot(document.getElementById("root")!).render(<App />);

  // 启动成功后清空 chunk 重试计数，保证下次真出问题时还有自动恢复额度
  markAppLoadedOk();
}

// 登录凭证跨入口交接：带着 #handoff= 进来时，先写入会话并去掉 hash，再挂载应用
// （挂载后再处理的话登录页会先闪一下，React Router 也已经按 /auth 初始化）。
// 没有 #handoff= 时立即挂载，不影响正常启动。
consumeEntryHandoff().then(renderApp, renderApp);
