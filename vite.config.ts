import { defineConfig } from "vite";
import react from "@vitejs/plugin-react-swc";
import path from "path";
import fs from "fs";
import { componentTagger } from "lovable-tagger";

/**
 * ============================================================
 * 前端环境变量「仓库 .env 唯一真相」固化（2026-12-14）
 * ============================================================
 * 背景：Cloudflare Pages 构建时 `Exited with error code: 1`，
 * 真因是 CF 面板里存着 `VITE_SUPABASE_ANON_KEY`（云端 anon），
 * 它被注入到构建进程的 process.env；而 Vite 的 loadEnv() 里
 * **process.env 的优先级高于 .env 文件**，于是云端 key 被内联进产物，
 * 再被 scripts/verify-no-cloud-refs.js 拦下（anon ref=mnwzvtvyauyxwowjjsmf）。
 *
 * 所以这里不用 vite 的 loadEnv() 读值，而是直接解析 .env / .env.local，
 * 再把结果钉回 process.env（覆盖面板注入），并用 define 做第二层硬覆盖。
 * 想临时让外部变量生效：构建时加 ZKZY_ALLOW_ENV_OVERRIDE=1。
 */
const parseEnvFile = (file: string, into: Record<string, string>) => {
  if (!fs.existsSync(file)) return;
  const text = fs.readFileSync(file, "utf8");
  for (const raw of text.split(/\r?\n/)) {
    const line = raw.trim();
    if (!line || line.startsWith("#")) continue;
    const eq = line.indexOf("=");
    if (eq <= 0) continue;
    const key = line.slice(0, eq).trim();
    if (!key) continue;
    let val = line.slice(eq + 1).trim();
    if (
      (val.startsWith('"') && val.endsWith('"')) ||
      (val.startsWith("'") && val.endsWith("'"))
    ) {
      val = val.slice(1, -1);
    }
    into[key] = val;
  }
};

const fileEnv: Record<string, string> = {};
parseEnvFile(path.resolve(__dirname, ".env"), fileEnv);
parseEnvFile(path.resolve(__dirname, ".env.local"), fileEnv); // .env.local 覆盖 .env

const ALLOW_ENV_OVERRIDE = process.env.ZKZY_ALLOW_ENV_OVERRIDE === "1";
if (!ALLOW_ENV_OVERRIDE) {
  // 硬钉：让 Vite 自己的 env 注入也拿到文件值，无视 CF 面板/宿主环境变量
  for (const [k, v] of Object.entries(fileEnv)) {
    if (k.startsWith("VITE_")) process.env[k] = v;
  }
}

const pin = (key: string) => JSON.stringify(fileEnv[key] ?? "");

const jwtRefOf = (token: string): string => {
  try {
    const payload = token.split(".")[1] || "";
    const json = JSON.parse(Buffer.from(payload, "base64").toString("utf8"));
    return typeof json?.ref === "string" ? json.ref : "(no-ref)";
  } catch {
    return "(unparsed)";
  }
};

// 构建日志里直接打印最终生效的值，CF 构建日志一眼可查
console.log(
  `[env-pin] 源=仓库 .env${ALLOW_ENV_OVERRIDE ? "（允许 process.env 覆盖）" : "（忽略 process.env 覆盖）"}`
);
console.log(`[env-pin] VITE_SUPABASE_URL=${fileEnv.VITE_SUPABASE_URL ?? ""}`);
console.log(`[env-pin] VITE_SUPABASE_ANON_KEY ref=${jwtRefOf(fileEnv.VITE_SUPABASE_ANON_KEY ?? "")}`);
console.log(`[env-pin] VITE_SUPABASE_PROJECT_ID=${fileEnv.VITE_SUPABASE_PROJECT_ID ?? ""}`);

// https://vitejs.dev/config/
export default defineConfig(({ mode }) => ({
  // 第二层硬覆盖：即便有其它插件/路径把 import.meta.env 打平，也强制用文件值
  define: {
    "import.meta.env.VITE_SUPABASE_URL": pin("VITE_SUPABASE_URL"),
    "import.meta.env.VITE_SUPABASE_ANON_KEY": pin("VITE_SUPABASE_ANON_KEY"),
    "import.meta.env.VITE_SUPABASE_PUBLISHABLE_KEY": pin("VITE_SUPABASE_PUBLISHABLE_KEY"),
    "import.meta.env.VITE_SUPABASE_PROJECT_ID": pin("VITE_SUPABASE_PROJECT_ID"),
  },
  server: {
    host: "::",
    port: 8080,
  },
  plugins: [
    react(),
    mode === 'development' &&
    componentTagger(),
  ].filter(Boolean),
  
  // 优化依赖预构建
  optimizeDeps: {
    include: [
      'react',
      'react-dom',
      'react/jsx-runtime',
      'react-router-dom',
      '@supabase/supabase-js',
      '@tanstack/react-query',
      'recharts',
      // ✅ 包含所有 @radix-ui 组件，确保正确预构建和初始化顺序
      '@radix-ui/react-dialog',
      '@radix-ui/react-select',
      '@radix-ui/react-tabs',
      '@radix-ui/react-dropdown-menu',
      '@radix-ui/react-tooltip',
      '@radix-ui/react-toast',
      '@radix-ui/react-checkbox',
      '@radix-ui/react-switch',
      '@radix-ui/react-popover',
      '@radix-ui/react-label',
      '@radix-ui/react-slot',
      // ✅ 包含其他可能依赖 React 的库
      'lucide-react',
      'class-variance-authority',
      'clsx',
      'tailwind-merge',
    ],
    exclude: ['xlsx'],
    // ✅ 强制重新构建，确保所有依赖正确初始化
    force: true,
    // ✅ 使用 esbuild 选项，确保正确的模块格式
    esbuildOptions: {
      target: 'es2015',
    },
  },
  
  resolve: {
    alias: {
      "@": path.resolve(__dirname, "./src"),
    },
    // ✅ 保持这个 dedupe 配置，这是解决 "Multiple React Instances" 问题的核心
    dedupe: [
      'react', 
      'react-dom',
      'react/jsx-runtime',
      '@radix-ui/react-tooltip',
      '@radix-ui/react-dialog',
      '@radix-ui/react-select',
      '@radix-ui/react-tabs',
      // 其他 radix 组件通常不需要手动列出，只要 react 核心被去重即可
    ],
    // ✅ 确保使用物理路径解析，避免符号链接导致的模块重复
    preserveSymlinks: false,
  },
  
  build: {
    assetsDir: 'assets',
    outDir: 'dist',
    base: '/',
    cssCodeSplit: true,
    assetsInlineLimit: 4096,
    
    // ✅ 修改 1: 使用更保守的目标版本，避免 TDZ (Temporal Dead Zone) 错误
    // es2015 使用更传统的模块系统，避免 ESNext 的激进优化导致的初始化顺序问题
    target: 'es2015', 
    minify: 'esbuild',
    sourcemap: false,

    // ✅ P0-PERF-1：主站首屏不再预载图表块。
    // charts 只被路由级懒加载页面引用；但 victory-vendor 转发 d3-* 会产生
    // 「首屏块 → 图表块」的反向静态边，让 Vite 的自动 modulepreload 命中它。
    // 这里只对主站 index.html 的预载清单做过滤，partner.html（概览页首屏
    // 就要图表）保持原样，避免拖慢合作方门户。
    modulePreload: {
      polyfill: true,
      resolveDependencies(_filename, deps, context) {
        if (context?.hostType !== 'html' || !/(^|\/)index\.html$/.test(context.hostId)) {
          return deps;
        }
        return deps.filter((dep) => !/[\\/]charts-[^\\/]*\.js$/.test(dep));
      },
    },

    rollupOptions: {
      input: {
        main: path.resolve(__dirname, 'index.html'),
        partner: path.resolve(__dirname, 'partner.html'),
      },
      output: {
        format: 'es',
        chunkFileNames: 'assets/[name]-[hash:8].js',
        entryFileNames: 'assets/[name]-[hash:8].js',
        assetFileNames: (assetInfo) => {
          const info = assetInfo.name?.split('.') || [];
          const ext = info[info.length - 1] || 'unknown';
          if (/png|jpe?g|svg|gif|tiff|bmp|ico/i.test(ext)) {
            return 'assets/images/[name]-[hash:8].[ext]';
          } else if (/woff2?|ttf|eot/i.test(ext)) {
            return 'assets/fonts/[name]-[hash:8].[ext]';
          }
          return 'assets/[name]-[hash:8].[ext]';
        },
        
        // ✅ P0-PERF-1：逐项判断拆包，避免 catch-all 把图表库再吞回首屏
        // 拆分目标（gzip / 首屏依赖关系）：
        //   react-core  —— react/react-dom/scheduler/react-is，必进首屏（约 45 KB gz）
        //   ui-radix    —— @radix-ui/*，必进首屏
        //   charts      —— recharts + victory-vendor + d3-*，仅路由懒加载页面引用，不进首屏
        //   vendor-misc —— 其余 node_modules（含 lucide/query/router 等），必进首屏
        // 判断顺序：先特殊单包 → 再 charts → 再 react-core/ui-radix → 最后 misc。
        manualChunks: (id) => {
          const norm = id.replace(/\\/g, '/');
          const nm = norm.lastIndexOf('node_modules/');
          if (nm === -1) {
            return; // 非 node_modules（业务代码）交给 Rollup 自动分割
          }

          // 取包名：支持嵌套 node_modules 与 @scope/name
          const parts = norm.slice(nm + 'node_modules/'.length).split('/');
          const pkg = parts[0].startsWith('@') ? `${parts[0]}/${parts[1] || ''}` : parts[0];

          if (pkg === 'xlsx') return 'xlsx-vendor';
          if (pkg === '@supabase/supabase-js' || pkg.startsWith('@supabase/')) return 'supabase-vendor';
          if (pkg === 'date-fns' || pkg.startsWith('date-fns/')) return 'date-fns-vendor';
          if (pkg === 'zod') return 'zod-vendor';

          // charts：recharts 及其独占依赖。d3-* 全部归入，确保 victory-vendor 的
          // 转发边落在同一块内，不产生「首屏块 → 图表块」的反向边。
          if (
            pkg === 'recharts' ||
            pkg === 'victory-vendor' ||
            pkg === 'recharts-scale' ||
            pkg === 'react-smooth' ||
            pkg === 'react-resize-detector' ||
            pkg === 'decimal.js-light' ||
            pkg === 'internmap' ||
            pkg === 'delaunator' ||
            pkg === 'robust-predicates' ||
            pkg.startsWith('d3-')
          ) {
            return 'charts';
          }

          // react 核心（含 scheduler / react-is，避免被 charts 或 misc 反向引用）
          if (pkg === 'react' || pkg === 'react-dom' || pkg === 'scheduler' || pkg === 'react-is') {
            return 'react-core';
          }

          if (pkg.startsWith('@radix-ui/')) return 'ui-radix';

          return 'vendor-misc';
        },
      },
    },
    chunkSizeWarningLimit: 1000,
  },
}));