-- =====================================================================
--  النسخة الأسبوعية بالإيميل: كل أحد 8 صباحاً بتوقيت الكويت (05:00 UTC)
--  تستدعي قاعدة البيانات الدالة السحابية weekly-backup التي ترسل ملف Excel
--  بجميع البيانات إلى مدير النظام.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create extension if not exists pg_cron;
create extension if not exists pg_net with schema extensions;

-- سر مشترك بين الجدولة والدالة السحابية (يُنشأ مرة واحدة فقط)
do $$
begin
  if not exists (select 1 from vault.secrets where name = 'backup_cron_secret') then
    perform vault.create_secret(encode(extensions.gen_random_bytes(24), 'hex'), 'backup_cron_secret');
  end if;
end $$;

create or replace function public.run_weekly_backup()
returns bigint language plpgsql security definer set search_path = public as $$
declare
  s text;
  rid bigint;
begin
  select decrypted_secret into s from vault.decrypted_secrets where name = 'backup_cron_secret';
  select net.http_post(
    url := 'https://kbmqlzoedtzqybbltery.supabase.co/functions/v1/weekly-backup',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-backup-secret', s),
    body := '{}'::jsonb,
    timeout_milliseconds := 120000
  ) into rid;
  return rid;
end $$;
revoke execute on function public.run_weekly_backup() from anon, authenticated, public;

-- تتحقق الدالة السحابية من سر الجدولة (لمفتاح الخدمة فقط)
create or replace function public.backup_secret_ok(p text)
returns boolean language sql security definer set search_path = public as $$
  select exists (select 1 from vault.decrypted_secrets where name = 'backup_cron_secret' and decrypted_secret = p);
$$;
revoke execute on function public.backup_secret_ok(text) from anon, authenticated, public;
grant execute on function public.backup_secret_ok(text) to service_role;

select cron.schedule('weekly-backup', '0 5 * * 0', 'select public.run_weekly_backup()');
