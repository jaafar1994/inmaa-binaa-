-- =====================================================================
--  دليل موظفي GRG عبر الخادم
--  الرمز السري للدليل لم يعد في كود الموقع. يُحفظ في Vault باسم grg_directory_token،
--  وتقرأه دالة الحافة grg-directory فقط (service_role).
--
--  لحفظ الرمز أو تغييره (من SQL Editor):
--    select vault.create_secret('<الرمز>', 'grg_directory_token');            -- أول مرة
--    select vault.update_secret((select id from vault.secrets where name = 'grg_directory_token'), '<الرمز الجديد>');
-- =====================================================================

create or replace function public.grg_directory_token()
returns text
language sql
security definer
set search_path = public
as $$
  select decrypted_secret from vault.decrypted_secrets where name = 'grg_directory_token';
$$;

revoke all on function public.grg_directory_token() from public, anon, authenticated;
grant execute on function public.grg_directory_token() to service_role;
