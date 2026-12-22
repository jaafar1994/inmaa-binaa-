-- =====================================================================
--  النسخة اليومية بالإيميل مع صور الفواتير: كل يوم 8 صباحاً بتوقيت الكويت (05:00 UTC)
--  بدل النسخة الأسبوعية. كل يوم: ملف Excel بكل البيانات + الملفات الجديدة
--  (الفواتير، إثباتات الدفع، الكفالات، ملفات PDF). يوم الأحد: كل الملفات من جديد.
--  إذا كبر الحجم تُقسم الملفات على أكثر من رسالة.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- ما أُرسل من الملفات (etag يكشف تغيّر محتوى الملف). لا وصول لأي مستخدم.
create table if not exists public.backup_files (
  path    text primary key,
  etag    text,
  sent_at timestamptz not null default now()
);
alter table public.backup_files enable row level security;
revoke all on public.backup_files from anon, authenticated;
grant select, insert, update on public.backup_files to service_role;

-- كل ملفات الحاوية الخاصة invoices باسم واضح ورقم المستند
create or replace function public.backup_file_list()
returns jsonb language sql stable security definer set search_path = public as $$
  with o as (
    select name path, metadata ->> 'eTag' etag, coalesce((metadata ->> 'size')::bigint, 0) size, created_at,
           regexp_replace(name, '^.*/', '') base,
           case when name like 'proof/%' then 'proof/' || split_part(name, '/', 2) else split_part(name, '/', 1) end k,
           case when name like 'proof/%' then split_part(name, '/', 3) else split_part(name, '/', 2) end ref
    from storage.objects where bucket_id = 'invoices' and metadata is not null
  ), x as (
    select o.*,
      case k when 'pr' then 'فواتير طلبات الشراء' when 'po' then 'فواتير أوامر الشراء'
             when 'proof/pr' then 'إثبات الدفع' when 'proof/po' then 'إثبات الدفع' when 'proof/sup' then 'إثبات رصيد الموردين'
             when 'warranty' then 'الكفالات' when 'po_pdf' then 'ملفات أوامر الشراء' when 'rfq_pdf' then 'ملفات عروض السعر'
             else 'أخرى' end kind,
      coalesce(case
        when k in ('pr', 'proof/pr') then (select p.number || coalesce(' (' || po.number || ')', '') from purchase_requests p left join purchase_orders po on po.id = p.po_id where p.id::text = ref)
        when k in ('po', 'proof/po', 'po_pdf') then (select number from purchase_orders where id::text = ref)
        when k = 'rfq_pdf' then (select number from rfqs where id::text = ref)
        when k = 'proof/sup' then (select name from suppliers where id::text = ref)
      end, ref) doc
    from o
  )
  select coalesce(jsonb_agg(jsonb_build_object(
      'path', x.path, 'etag', x.etag, 'size', x.size, 'kind', x.kind, 'doc', x.doc, 'date', bk_ts(x.created_at),
      'file', x.kind || '/' || regexp_replace(x.doc, '[\\/:*?"<>|]', '-', 'g') || ' - ' || x.ref || '_' || x.base,
      'sent_at', case when f.etag is not distinct from x.etag then f.sent_at end) order by x.created_at, x.path), '[]')
  from x left join backup_files f on f.path = x.path;
$$;
revoke execute on function public.backup_file_list() from anon, authenticated, public;
grant execute on function public.backup_file_list() to service_role;

-- تسجيل ما وصل فعلاً لخدمة الإيميل
create or replace function public.backup_mark_files(p_files jsonb)
returns void language sql security definer set search_path = public as $$
  insert into backup_files (path, etag, sent_at)
  select f ->> 'path', f ->> 'etag', now() from jsonb_array_elements(p_files) f
  on conflict (path) do update set etag = excluded.etag, sent_at = excluded.sent_at;
$$;
revoke execute on function public.backup_mark_files(jsonb) from anon, authenticated, public;
grant execute on function public.backup_mark_files(jsonb) to service_role;

-- استدعاء الدالة السحابية (p_body فارغ = بداية نسخة، وإلا فهو الجزء التالي من نفس النسخة)
create or replace function public.run_daily_backup(p_body jsonb default '{}'::jsonb)
returns bigint language plpgsql security definer set search_path = public as $$
declare
  s text;
  rid bigint;
begin
  select decrypted_secret into s from vault.decrypted_secrets where name = 'backup_cron_secret';
  select net.http_post(
    url := 'https://kbmqlzoedtzqybbltery.supabase.co/functions/v1/weekly-backup',
    headers := jsonb_build_object('Content-Type', 'application/json', 'x-backup-secret', s),
    body := p_body,
    timeout_milliseconds := 120000
  ) into rid;
  return rid;
end $$;
revoke execute on function public.run_daily_backup(jsonb) from anon, authenticated, public;
grant execute on function public.run_daily_backup(jsonb) to service_role;

-- الجدولة: يومياً بدل الأسبوعية
select cron.unschedule(jobid) from cron.job where jobname = 'weekly-backup';
select cron.schedule('daily-backup', '0 5 * * *', 'select public.run_daily_backup()');
