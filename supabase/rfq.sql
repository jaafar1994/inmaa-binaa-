-- =====================================================================
--  طلب عرض سعر فقط (RFQ) — بدون موافقات
--  1) مقدم الطلب يقدّم الأصناف والكميات  2) مدير المشتريات يرسل للموردين ويسجّل أسعارهم ويقارن ويعتمد الأفضل
-- =====================================================================
create table if not exists public.rfqs (
  id                   bigint generated always as identity primary key,
  number               text unique,
  warehouse_id         bigint references public.warehouses(id),
  unit_id              bigint references public.building_units(id) on delete set null,
  request_type         text check (request_type in ('maintenance', 'contracting')),
  needed_by            date,
  notes                text,
  status               text not null default 'open' check (status in ('open', 'closed')),
  chosen_supplier_id   bigint references public.suppliers(id),
  closed_at            timestamptz,
  pr_id                bigint references public.purchase_requests(id) on delete set null,
  created_by           uuid default auth.uid() references public.profiles(id),
  created_at           timestamptz not null default now()
);
create table if not exists public.rfq_lines (
  id        bigint generated always as identity primary key,
  rfq_id    bigint not null references public.rfqs(id) on delete cascade,
  item_id   bigint not null references public.items(id),
  quantity  numeric(14,3) not null check (quantity > 0),
  unit      text
);
create table if not exists public.rfq_suppliers (
  id             bigint generated always as identity primary key,
  rfq_id         bigint not null references public.rfqs(id) on delete cascade,
  supplier_id    bigint not null references public.suppliers(id),
  sent_at        timestamptz,
  quoted_at      timestamptz,
  delivery_days  integer check (delivery_days >= 0),
  quote_notes    text,
  unique (rfq_id, supplier_id)
);
create table if not exists public.rfq_quotes (
  id                bigint generated always as identity primary key,
  rfq_supplier_id   bigint not null references public.rfq_suppliers(id) on delete cascade,
  rfq_line_id       bigint not null references public.rfq_lines(id) on delete cascade,
  unit_price        numeric(14,3) not null check (unit_price >= 0),
  unique (rfq_supplier_id, rfq_line_id)
);
create index if not exists rfq_lines_rfq_idx on public.rfq_lines(rfq_id);
create index if not exists rfq_suppliers_rfq_idx on public.rfq_suppliers(rfq_id);
create index if not exists rfq_quotes_sup_idx on public.rfq_quotes(rfq_supplier_id);

drop trigger if exists trg_rfq_number on public.rfqs;
create trigger trg_rfq_number before insert on public.rfqs
  for each row execute function public.set_doc_number('RFQ');
drop trigger if exists trg_unit_wh_rfq on public.rfqs;
create trigger trg_unit_wh_rfq before insert or update of unit_id, warehouse_id on public.rfqs
  for each row execute function public.check_unit_warehouse();

-- permission "rfq" = handle quotations (default: purchasing). Submitting one needs "pr".
create or replace function public.role_perm_default(p_role text, p_key text)
returns boolean language sql immutable as $$
  select case
    when p_role = 'admin' then true
    when p_key like 'view\_%' then true
    when p_key = 'see_all_pr' then p_role <> 'requester'
    when p_key = 'warehouses' then p_role in ('storekeeper')
    when p_key in ('buildings', 'items', 'categories') then p_role in ('storekeeper', 'purchasing')
    when p_key in ('suppliers', 'price', 'po', 'rfq') then p_role in ('purchasing')
    when p_key = 'move' then p_role in ('storekeeper')
    when p_key = 'pr' then p_role in ('purchasing', 'storekeeper', 'requester')
    when p_key in ('gm', 'approve') then p_role in ('general_manager')
    when p_key = 'receive' then p_role in ('storekeeper')
    else false
  end
$$;

-- the creator may change his request while it is open and no supplier has been asked yet
create or replace function public.rfq_owner_can_edit(p_rfq bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from rfqs r where r.id = p_rfq and r.created_by = auth.uid() and r.status = 'open'
                 and not exists (select 1 from rfq_suppliers s where s.rfq_id = r.id))
$$;

alter table public.rfqs enable row level security;
alter table public.rfq_lines enable row level security;
alter table public.rfq_suppliers enable row level security;
alter table public.rfq_quotes enable row level security;
drop policy if exists "rfq_read" on public.rfqs;
drop policy if exists "rfq_write" on public.rfqs;
create policy "rfq_read" on public.rfqs for select to authenticated
  using (public.has_perm('rfq') or public.can_see_pr(created_by));
drop policy if exists "rfq_insert" on public.rfqs;
create policy "rfq_insert" on public.rfqs for insert to authenticated
  with check ((public.has_perm('pr') or public.has_perm('rfq')) and created_by = auth.uid() and status = 'open');
drop policy if exists "rfq_update" on public.rfqs;
create policy "rfq_update" on public.rfqs for update to authenticated
  using (public.has_perm('rfq') or public.rfq_owner_can_edit(id)) with check (true);
drop policy if exists "rfq_delete" on public.rfqs;
create policy "rfq_delete" on public.rfqs for delete to authenticated
  using (public.has_perm('rfq') or public.has_perm('delete') or public.rfq_owner_can_edit(id));

drop policy if exists "rfq_read" on public.rfq_lines;
drop policy if exists "rfq_write" on public.rfq_lines;
create policy "rfq_read" on public.rfq_lines for select to authenticated
  using (exists (select 1 from public.rfqs r where r.id = rfq_id and (public.has_perm('rfq') or public.can_see_pr(r.created_by))));
create policy "rfq_write" on public.rfq_lines for all to authenticated
  using (public.has_perm('rfq') or public.rfq_owner_can_edit(rfq_id))
  with check (public.has_perm('rfq') or public.rfq_owner_can_edit(rfq_id));

do $$
declare tb text;
begin
  foreach tb in array array['rfq_suppliers', 'rfq_quotes'] loop
    execute format('drop policy if exists "rfq_read" on public.%I', tb);
    execute format('drop policy if exists "rfq_write" on public.%I', tb);
    execute format('create policy "rfq_write" on public.%I for all to authenticated using (public.has_perm(''rfq'')) with check (public.has_perm(''rfq''))', tb);
  end loop;
end $$;
create policy "rfq_read" on public.rfq_suppliers for select to authenticated
  using (exists (select 1 from public.rfqs r where r.id = rfq_id and (public.has_perm('rfq') or public.can_see_pr(r.created_by))));
create policy "rfq_read" on public.rfq_quotes for select to authenticated
  using (exists (select 1 from public.rfq_suppliers s join public.rfqs r on r.id = s.rfq_id
                 where s.id = rfq_supplier_id and (public.has_perm('rfq') or public.can_see_pr(r.created_by))));

do $$
declare tb text;
begin
  foreach tb in array array['rfqs', 'rfq_lines', 'rfq_suppliers', 'rfq_quotes'] loop
    execute format('revoke all on public.%I from anon, public', tb);
    execute format('grant select, insert, update, delete on public.%I to authenticated', tb);
  end loop;
end $$;
revoke execute on function public.rfq_owner_can_edit(bigint) from anon, public;
grant execute on function public.rfq_owner_can_edit(bigint) to authenticated;

-- notifications: new request → purchasing; best offer chosen → the requester
create or replace function public.rfq_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare who text; wname text; sup text;
begin
  if tg_op = 'INSERT' then
    select coalesce(full_name, '') into who from profiles where id = new.created_by;
    select coalesce(name_ar, '') into wname from warehouses where id = new.warehouse_id;
    perform notify_roles(array['purchasing'], new.created_by, 'rfq_new',
      'طلب عرض سعر جديد', 'New request for quotation',
      new.number || ' — ' || who || case when wname <> '' then ' — ' || wname else '' end, '#/rfq/' || new.id);
  elsif new.status = 'closed' and old.status = 'open' and new.created_by is distinct from auth.uid() then
    select name into sup from suppliers where id = new.chosen_supplier_id;
    perform notify_users(array[new.created_by], 'rfq_done',
      'تم تسعير طلب عرض السعر', 'Quotation request completed',
      new.number || coalesce(' — ' || sup, ''), '#/rfq/' || new.id);
  end if;
  return new;
end $$;
drop trigger if exists trg_rfq_notify on public.rfqs;
create trigger trg_rfq_notify after insert or update of status on public.rfqs
  for each row execute function public.rfq_notify();
revoke execute on function public.rfq_notify() from anon, public, authenticated;

-- storage: RFQ PDFs for WhatsApp links
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('po')
              or (name like 'warranty/%' and public.has_perm('buildings'))
              or (name like 'po_pdf/%' and (public.has_perm('receive') or public.has_perm('move')))
              or (name like 'rfq_pdf/%' and public.has_perm('rfq'))));
