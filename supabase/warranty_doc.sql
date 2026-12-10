-- =====================================================================
--  صورة / ملف الكفالة — في المجلد الخاص invoices تحت warranty/
-- =====================================================================
alter table public.unit_warranties add column if not exists doc_path text;
alter table public.unit_warranties add column if not exists doc_name text;

-- storekeepers may also upload warranty files (only under warranty/)
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and (public.has_role(array['admin','purchasing']::text[])
              or (public.has_role(array['storekeeper']::text[]) and name like 'warranty/%')));
