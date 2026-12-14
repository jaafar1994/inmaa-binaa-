-- =====================================================================
--  الخلفية المتحركة للنظام (يرفع المدير الصور وتظهر لكل المستخدمين)
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- إعدادات عامة للنظام (مفتاح ← قيمة)
create table if not exists public.app_settings (
  key text primary key,
  value jsonb not null default '{}'::jsonb,
  updated_at timestamptz not null default now()
);
alter table public.app_settings enable row level security;

drop policy if exists app_settings_read on public.app_settings;
create policy app_settings_read on public.app_settings for select to authenticated
  using (public.my_role() is not null);
drop policy if exists app_settings_admin_write on public.app_settings;
create policy app_settings_admin_write on public.app_settings for all to authenticated
  using (public.my_role() = 'admin') with check (public.my_role() = 'admin');
grant select, insert, update, delete on public.app_settings to authenticated;

-- حاوية خاصة لصور الخلفية (صور فقط، حتى 5 ميغابايت)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('backgrounds', 'backgrounds', false, 5242880, array['image/jpeg', 'image/png', 'image/webp'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "backgrounds_read" on storage.objects;
create policy "backgrounds_read" on storage.objects for select to authenticated
  using (bucket_id = 'backgrounds' and public.my_role() is not null);
drop policy if exists "backgrounds_insert" on storage.objects;
create policy "backgrounds_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'backgrounds' and public.my_role() = 'admin');
drop policy if exists "backgrounds_update" on storage.objects;
create policy "backgrounds_update" on storage.objects for update to authenticated
  using (bucket_id = 'backgrounds' and public.my_role() = 'admin');
drop policy if exists "backgrounds_delete" on storage.objects;
create policy "backgrounds_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'backgrounds' and public.my_role() = 'admin');
