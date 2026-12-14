# 门禁报告（不更差）

- 生成时间：2026-12-14T06:44:20.840Z
- 基线文件：`.gate-baseline.json`
- 结论：✅ 通过

| 指标 | 当前 | 基线 | 变化 | 状态 |
| --- | ---: | ---: | ---: | --- |
| tsc error 总数 | 995 | 995 | 0 | 持平 |
| ESLint error | 578 | 578 | 0 | 持平 |
| ESLint warning | 134 | 135 | -1 | ✅ 收紧 |
| `as any` 次数 | 110 | 110 | 0 | 持平 |
| `: any` 次数 | 366 | 366 | 0 | 持平 |

## tsc error 分布

- `TS6133`: 954
- `TS6192`: 22
- `TS6196`: 9
- `TS2339`: 6
- `TS2739`: 3
- `TS6198`: 1

## any 逃逸 Top 10

- 32 × `src/pages/PartnerHierarchyManagement.tsx`
- 21 × `src/pages/BusinessEntry/hooks/useExcelImportWithUpdate.ts`
- 16 × `src/components/permissions/UserManagement.tsx`
- 15 × `src/pages/internal/FleetManagerConfig.tsx`
- 14 × `src/utils/enhancedValidationUtils.ts`
- 13 × `src/utils/enhancedLoggingUtils.ts`
- 11 × `src/components/contracts/ContractPermissionManager.tsx`
- 11 × `src/pages/BusinessEntry/components/ReactSelectCreatable.tsx`
- 10 × `src/pages/mobile/MobileHome.tsx`
- 10 × `src/utils/resourceLoader.ts`

> 说明：本门禁只锁定「不得更差」。当前 900+ 条 tsc 告警以「未使用声明」为主，
> 属于历史存量，清理由专项任务逐步推进（每清一批，基线自动收紧一批）。
