# 贡献流程（CONTRIBUTING）

本仓库线上走 Cloudflare Pages **Direct Upload**，`.github/workflows` 的 CI 不直接决定线上产物。
因此流程纪律必须写死在这里，而不是指望 CI 兜底。

## 分支与合并

1. **禁止直接 push `main`。** 一律从 `main` 切 `fix/<简述>` 或 `feat/<简述>` 分支。
2. 提交 PR，填写 `.github/pull_request_template.md` 全部字段（改了什么 / 影响面 / 回滚方式 / 门禁输出 / 是否碰迁移或密钥）。
3. 合并前必须满足：
   - `npm run gate` 通过（**没有任何指标比基线更差**）；
   - `npx tsc --noEmit -p tsconfig.app.json` 通过；
   - `npx vitest run` 通过；
   - 至少一人 review。
4. 合并后删分支，不在 `main` 上补提交「顺手改」。

## 门禁（gate）

- 脚本：`node scripts/gate-check.mjs`，基线：`.gate-baseline.json`，报告：`docs/gate-report.md`。
- 设计是 **ratchet（只许下降）**：当前值高于基线 → exit 1；低于基线 → 自动收紧基线。
- 不要为了让构建变绿去 `--update-baseline` 放宽基线。确需放宽，单独开 PR 说明原因，让 diff 被 review。
- `npm run build` 已串联 gate，门禁不过构建不过。

## 类型与 `any`

- 新代码禁止新增 `as any` / `: any` 逃逸；存量由基线锁定，只许减少。
- 不要把 `tsconfig.app.json` 的严格开关再关回去来「修复」报错。

## 迁移与密钥

- `supabase/migrations/` 的改动一律单独 PR，附执行顺序与回滚脚本。
- 密钥、`.env`、JWT 不进仓库、不进 PR diff；线上值只改部署平台的环境配置。

## 验证命令速查

```bash
npx tsc --noEmit -p tsconfig.app.json   # 项目口径类型检查
npm run gate                            # 不更差门禁
npx vitest run                          # 单测
node scripts/verify-build.js            # 构建产物校验（需已有 dist）
```
