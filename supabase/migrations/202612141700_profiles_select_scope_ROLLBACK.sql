-- 回滚 202612141700_profiles_select_scope
--
-- 注意：回滚会把 profiles 恢复成「任何登录用户可读全表 email/phone/username」，
-- 仅在名录视图方案导致业务中断时临时使用。回滚后请立即排障并重新收口。
--
-- profiles_directory 视图本身无副作用（只读非敏感列），默认保留；
-- 如需彻底回到改动前状态，取消最后一行注释。

BEGIN;

DROP POLICY IF EXISTS profiles_authenticated_select ON public.profiles;

CREATE POLICY profiles_authenticated_select ON public.profiles
  FOR SELECT
  TO authenticated
  USING (true);

COMMIT;

NOTIFY pgrst, 'reload schema';

-- DROP VIEW IF EXISTS public.profiles_directory;
