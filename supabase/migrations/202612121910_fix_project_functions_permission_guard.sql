\set ON_ERROR_STOP on
BEGIN;
DO $$
DECLARE d text;
BEGIN
  -- 1) save_project_with_chains_fixed
  SELECT pg_get_functiondef(p.oid) INTO d FROM pg_proc p
   WHERE p.pronamespace='public'::regnamespace AND p.proname='save_project_with_chains_fixed';
  IF position('权限不足：仅内部人员或车队长可以保存项目' in d) > 0 THEN
    RAISE NOTICE 'skip save_project_with_chains_fixed (already guarded)';
  ELSE
    IF position('RAISE NOTICE ''开始保存项目'';' in d) = 0 THEN RAISE EXCEPTION 'anchor1 not found'; END IF;
    d := replace(d, '    RAISE NOTICE ''开始保存项目'';',
      '    -- 权限校验：仅内部人员或车队长可以保存项目（2026-12-12 补充）' || chr(10) ||
      '    IF NOT (public.is_internal_user()' || chr(10) ||
      '          OR EXISTS (SELECT 1 FROM public.profiles pr WHERE pr.id = auth.uid() AND pr.role::text = ''fleet_manager'')) THEN' || chr(10) ||
      '        RAISE EXCEPTION ''权限不足：仅内部人员或车队长可以保存项目'';' || chr(10) ||
      '    END IF;' || chr(10) || '    ' || 'RAISE NOTICE ''开始保存项目'';');
    EXECUTE d;
  END IF;
  -- 2) update_project_chains_incremental
  SELECT pg_get_functiondef(p.oid) INTO d FROM pg_proc p
   WHERE p.pronamespace='public'::regnamespace AND p.proname='update_project_chains_incremental';
  IF position('权限不足：仅内部人员或车队长可以修改项目' in d) > 0 THEN
    RAISE NOTICE 'skip update_project_chains_incremental (already guarded)';
  ELSE
    IF position('RAISE NOTICE ''开始增量更新项目链路'';' in d) = 0 THEN RAISE EXCEPTION 'anchor2 not found'; END IF;
    d := replace(d, '    RAISE NOTICE ''开始增量更新项目链路'';',
      '    -- 权限校验：仅内部人员或车队长可以修改项目（2026-12-12 补充）' || chr(10) ||
      '    IF NOT (public.is_internal_user()' || chr(10) ||
      '          OR EXISTS (SELECT 1 FROM public.profiles pr WHERE pr.id = auth.uid() AND pr.role::text = ''fleet_manager'')) THEN' || chr(10) ||
      '        RAISE EXCEPTION ''权限不足：仅内部人员或车队长可以修改项目'';' || chr(10) ||
      '    END IF;' || chr(10) || '    ' || 'RAISE NOTICE ''开始增量更新项目链路'';');
    EXECUTE d;
  END IF;
END $$;
NOTIFY pgrst, 'reload schema';
COMMIT;
select p.proname, position('权限不足' in pg_get_functiondef(p.oid)) > 0 as guarded, p.prosecdef
from pg_proc p where p.pronamespace='public'::regnamespace and p.proname in ('save_project_with_chains_fixed','update_project_chains_incremental');
