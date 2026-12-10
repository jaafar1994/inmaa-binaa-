-- Private bucket for supplier invoices (PDF / images, max 10 MB)
insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('invoices', 'invoices', false, 10485760, array['application/pdf', 'image/jpeg', 'image/png', 'image/webp', 'image/heic'])
on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit, allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists "invoices_read" on storage.objects;
create policy "invoices_read" on storage.objects for select to authenticated
  using (bucket_id = 'invoices' and public.my_role() is not null);
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and public.has_role(array['admin','purchasing']::text[]));
drop policy if exists "invoices_update" on storage.objects;
create policy "invoices_update" on storage.objects for update to authenticated
  using (bucket_id = 'invoices' and public.has_role(array['admin','purchasing']::text[]));
drop policy if exists "invoices_delete" on storage.objects;
create policy "invoices_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'invoices' and public.has_role(array['admin','purchasing']::text[]));
