
-- ---------- Per-account permissions (صلاحيات كل حساب) ----------
-- profiles.perms holds only the admin's overrides, e.g. {"move": true, "view_reports": false};
-- anything not listed follows the account's role. System admins always have every permission.
alter table public.profiles add column if not exists perms jsonb not null default '{}'::jsonb;

create or replace function public.role_perm_default(p_role text, p_key text)
returns boolean language sql immutable as $$
  select case
    when p_role = 'admin' then true
    when p_key like 'view\_%' then true
    when p_key = 'see_all_pr' then p_role <> 'requester'
    when p_key = 'warehouses' then p_role in ('storekeeper')
    when p_key in ('buildings', 'items', 'categories') then p_role in ('storekeeper', 'purchasing')
    when p_key in ('suppliers', 'price', 'po') then p_role in ('purchasing')
    when p_key = 'move' then p_role in ('storekeeper')
    when p_key = 'pr' then p_role in ('purchasing', 'storekeeper', 'requester')
    when p_key in ('gm', 'approve') then p_role in ('general_manager')
    when p_key = 'receive' then p_role in ('storekeeper')
    else false
  end
$$;

create or replace function public.has_perm(p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select case when p.role::text = 'admin' then true
                else coalesce((p.perms ->> p_key)::boolean, public.role_perm_default(p.role::text, p_key)) end
      from public.profiles p where p.id = auth.uid() and p.active), false)
$$;
revoke execute on function public.has_perm(text) from anon, public;
grant execute on function public.has_perm(text) to authenticated;


create or replace function public.can_see_pr(p_requested_by uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select my_role() is not null and (has_perm('see_all_pr') or p_requested_by = auth.uid())
$$;

create or replace function public.can_edit_pr(p_id bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from purchase_requests r where r.id = p_id and (
           (r.status::text = 'submitted' and r.requested_by = auth.uid())
        or (r.status::text in ('submitted', 'returned') and has_perm('price'))))
$$;

create or replace function public.guard_profile_role()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if (new.role is distinct from old.role or new.active is distinct from old.active or new.perms is distinct from old.perms)
     and not has_role(array['admin']::text[]) then
    raise exception 'NOT_ALLOWED';
  end if;
  if old.id = auth.uid() and (new.role <> 'admin' or not new.active) and old.role = 'admin'
     and not exists (select 1 from profiles where role = 'admin' and active and id <> old.id) then
    raise exception 'LAST_ADMIN';
  end if;
  return new;
end $$;

create or replace function public.receive_po_line(p_line_id bigint, p_qty numeric, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare l record; po record; remaining numeric;
begin
  if not has_perm('receive') then
    raise exception 'NOT_ALLOWED';
  end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Quantity must be positive'; end if;

  select * into l from purchase_order_lines where id = p_line_id for update;
  if not found then raise exception 'PO line not found'; end if;
  select * into po from purchase_orders where id = l.order_id for update;
  if po.status not in ('approved', 'sent', 'partially_received') then
    raise exception 'PO_NOT_RECEIVABLE';
  end if;

  remaining := l.quantity - l.received_qty;
  if p_qty > remaining then raise exception 'OVER_RECEIPT: remaining is %', remaining; end if;

  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, unit_cost, ref_type, ref_id, note)
  values ('receipt', l.item_id, po.warehouse_id, p_qty, l.unit_price, 'po', po.id, coalesce(p_note, po.number));

  update purchase_order_lines set received_qty = received_qty + p_qty where id = p_line_id;
  update items set unit_cost = l.unit_price where id = l.item_id and l.unit_price > 0;

  update purchase_orders set status =
    case when not exists (select 1 from purchase_order_lines where order_id = po.id and received_qty < quantity)
         then 'received'::po_status else 'partially_received'::po_status end
  where id = po.id;
end $$;

create or replace function public.transfer_stock(p_item bigint, p_from bigint, p_to bigint, p_qty numeric, p_note text default null)
returns void language plpgsql security definer set search_path = public as $$
declare t_id bigint;
begin
  if not has_perm('move') then raise exception 'NOT_ALLOWED'; end if;
  if p_from = p_to then raise exception 'SAME_WAREHOUSE'; end if;
  if p_qty is null or p_qty <= 0 then raise exception 'Quantity must be positive'; end if;

  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, ref_type, note)
  values ('transfer_out', p_item, p_from, -p_qty, 'transfer', p_note) returning id into t_id;
  insert into stock_movements (movement_type, item_id, warehouse_id, quantity, ref_type, ref_id, note)
  values ('transfer_in', p_item, p_to, p_qty, 'transfer', t_id, p_note);
  update stock_movements set ref_id = t_id where id = t_id;
end $$;

create or replace function public.set_po_status(p_id bigint, p_status po_status)
returns void language plpgsql security definer set search_path = public as $$
declare cur po_status;
begin
  select status into cur from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  if p_status = 'approved' then
    if not has_perm('approve') then raise exception 'NOT_ALLOWED'; end if;
    if cur <> 'draft' then raise exception 'INVALID_STATUS'; end if;
    update purchase_orders set status = 'approved', approved_by = auth.uid() where id = p_id;
  elsif p_status = 'sent' then
    if not has_perm('po') then raise exception 'NOT_ALLOWED'; end if;
    if cur <> 'approved' then raise exception 'INVALID_STATUS'; end if;
    update purchase_orders set status = 'sent' where id = p_id;
  elsif p_status = 'cancelled' then
    if not has_perm('po') then raise exception 'NOT_ALLOWED'; end if;
    if cur not in ('draft', 'approved', 'sent') then raise exception 'INVALID_STATUS'; end if;
    update purchase_orders set status = 'cancelled' where id = p_id;
  else
    raise exception 'INVALID_STATUS';
  end if;
end $$;

create or replace function public.pr_action(p_id bigint, p_action text, p_comment text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare pr record; nxt pr_status; po_new bigint; c text := nullif(trim(p_comment), '');
begin
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;

  if p_action = 'price' then                       -- مدير المشتريات: إرسال للمدير العام
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status not in ('submitted', 'returned') then raise exception 'INVALID_STATUS'; end if;
    if pr.supplier_id is null then raise exception 'NEED_SUPPLIER'; end if;
    if not exists (select 1 from purchase_request_lines where request_id = p_id) then raise exception 'NEED_LINES'; end if;
    if exists (select 1 from purchase_request_lines where request_id = p_id and coalesce(unit_price, 0) <= 0) then
      raise exception 'NEED_PRICES';
    end if;
    nxt := 'priced';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, priced_by = auth.uid(), priced_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('gm_approve', 'gm_reject', 'gm_return') then   -- المدير العام
    if not has_perm('gm') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'priced' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'gm_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'gm_approve' then 'gm_approved' when 'gm_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, gm_by = auth.uid(), gm_at = now(), last_comment = c where id = p_id;

  elsif p_action = 'final_approve' then            -- مدير المشتريات: اعتماد نهائي وإصدار أمر الشراء
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'gm_approved' then raise exception 'INVALID_STATUS'; end if;
    insert into purchase_orders (supplier_id, warehouse_id, request_id, notes, status, approved_by, created_by)
    values (pr.supplier_id, pr.warehouse_id, pr.id, pr.notes, 'approved', pr.gm_by, auth.uid())
    returning id into po_new;
    insert into purchase_order_lines (order_id, item_id, quantity, unit_price, unit)
    select po_new, item_id, quantity, unit_price, unit from purchase_request_lines where request_id = p_id order by id;
    nxt := 'ordered';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, final_by = auth.uid(), final_at = now(), po_id = po_new where id = p_id;

  elsif p_action = 'cancel' then                   -- مقدم الطلب قبل التسعير
    if pr.status <> 'submitted' then raise exception 'INVALID_STATUS'; end if;
    if pr.requested_by <> auth.uid() and not has_perm('delete') then raise exception 'NOT_ALLOWED'; end if;
    nxt := 'cancelled';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, last_comment = c where id = p_id;

  else
    raise exception 'INVALID_STATUS';
  end if;

  perform set_config('app.pr_transition', 'off', true);
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, p_action, pr.status, nxt, c);
  return po_new;
end $$;

create or replace function public.set_payment(p_kind text, p_id bigint, p_method text, p_cheque text, p_paid boolean)
returns void language plpgsql security definer set search_path = public as $$
declare m text := nullif(p_method, ''); c text; pr_id bigint; po_id bigint;
begin
  if not (has_perm('price') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  c := case when m = 'cheque' then nullif(trim(p_cheque), '') end;
  if m = 'cheque' and c is null then raise exception 'NEED_CHEQUE'; end if;
  if p_kind = 'pr' then
    pr_id := p_id;
    select r.po_id into po_id from purchase_requests r where r.id = p_id;
  else
    po_id := p_id;
    select o.request_id into pr_id from purchase_orders o where o.id = p_id;
  end if;
  if pr_id is not null then
    update purchase_requests set payment_method = m, cheque_no = c,
      paid_at = case when coalesce(p_paid, false) then coalesce(case when paid then paid_at end, now()) end,
      paid = coalesce(p_paid, false)
     where id = pr_id;
  end if;
  if po_id is not null then
    update purchase_orders set payment_method = m, cheque_no = c,
      paid_at = case when coalesce(p_paid, false) then coalesce(case when paid then paid_at end, now()) end,
      paid = coalesce(p_paid, false)
     where id = po_id;
  end if;
end $$;

create or replace function public.set_payment_proof(p_kind text, p_id bigint, p_path text, p_name text)
returns void language plpgsql security definer set search_path = public as $$
declare pr_id bigint; po_id bigint;
begin
  if not (has_perm('price') or has_perm('po')) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then pr_id := p_id; select r.po_id into po_id from purchase_requests r where r.id = p_id;
  else po_id := p_id; select o.request_id into pr_id from purchase_orders o where o.id = p_id; end if;
  if pr_id is not null then update purchase_requests set proof_path = nullif(p_path, ''), proof_name = nullif(p_name, '') where id = pr_id; end if;
  if po_id is not null then update purchase_orders set proof_path = nullif(p_path, ''), proof_name = nullif(p_name, '') where id = po_id; end if;
end $$;

-- Master data write policies
do $$
declare r record;
begin
  for r in select * from (values
      ('warehouses', 'warehouses'),
      ('buildings',  'buildings'),
      ('categories', 'categories'),
      ('items',      'items'),
      ('suppliers',  'suppliers')
    ) as v(tbl, perm)
  loop
    execute format('drop policy if exists "write_insert" on public.%I', r.tbl);
    execute format('drop policy if exists "write_update" on public.%I', r.tbl);
    execute format('drop policy if exists "write_delete" on public.%I', r.tbl);
    execute format($p$create policy "write_insert" on public.%I for insert to authenticated
                     with check (public.has_perm(%L))$p$, r.tbl, r.perm);
    execute format($p$create policy "write_update" on public.%I for update to authenticated
                     using (public.has_perm(%L))
                     with check (public.has_perm(%L))$p$, r.tbl, r.perm, r.perm);
    execute format($p$create policy "write_delete" on public.%I for delete to authenticated
                     using (public.has_perm('delete'))$p$, r.tbl);
  end loop;
end $$;

drop policy if exists "movements_insert" on public.stock_movements;
create policy "movements_insert" on public.stock_movements for insert to authenticated
  with check (public.has_perm('move')
              and movement_type in ('receipt','issue','adjustment')
              and created_by = auth.uid());

drop policy if exists "pr_insert" on public.purchase_requests;
create policy "pr_insert" on public.purchase_requests for insert to authenticated
  with check (public.has_perm('pr')
              and status = 'submitted' and requested_by = auth.uid());

drop policy if exists "pr_delete" on public.purchase_requests;
create policy "pr_delete" on public.purchase_requests for delete to authenticated
  using (status = 'submitted' and (requested_by = auth.uid() or public.has_perm('delete')));

drop policy if exists "po_insert" on public.purchase_orders;
create policy "po_insert" on public.purchase_orders for insert to authenticated
  with check (public.has_perm('po') and status = 'draft');

drop policy if exists "po_update" on public.purchase_orders;
create policy "po_update" on public.purchase_orders for update to authenticated
  using (status = 'draft' and public.has_perm('po'))
  with check (status = 'draft');

drop policy if exists "po_delete" on public.purchase_orders;
create policy "po_delete" on public.purchase_orders for delete to authenticated
  using (status = 'draft' and public.has_perm('po'));

drop policy if exists "pol_write" on public.purchase_order_lines;
create policy "pol_write" on public.purchase_order_lines for all to authenticated
  using (public.has_perm('po')
         and exists (select 1 from public.purchase_orders o where o.id = order_id and o.status = 'draft'))
  with check (public.has_perm('po')
         and exists (select 1 from public.purchase_orders o where o.id = order_id and o.status = 'draft'));

drop policy if exists "bu_insert" on public.building_units;
create policy "bu_insert" on public.building_units for insert to authenticated
  with check (public.has_perm('buildings'));

drop policy if exists "bu_update" on public.building_units;
create policy "bu_update" on public.building_units for update to authenticated
  using (public.has_perm('buildings'))
  with check (public.has_perm('buildings'));

drop policy if exists "bu_delete" on public.building_units;
create policy "bu_delete" on public.building_units for delete to authenticated
  using (public.has_perm('buildings'));

drop policy if exists "uw_insert" on public.unit_warranties;
create policy "uw_insert" on public.unit_warranties for insert to authenticated
  with check (public.has_perm('buildings'));

drop policy if exists "uw_update" on public.unit_warranties;
create policy "uw_update" on public.unit_warranties for update to authenticated
  using (public.has_perm('buildings'))
  with check (public.has_perm('buildings'));

drop policy if exists "uw_delete" on public.unit_warranties;
create policy "uw_delete" on public.unit_warranties for delete to authenticated
  using (public.has_perm('buildings'));

drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('po')
              or (name like 'warranty/%' and public.has_perm('buildings'))
              or (name like 'po_pdf/%' and (public.has_perm('receive') or public.has_perm('move')))));

drop policy if exists "invoices_update" on storage.objects;
create policy "invoices_update" on storage.objects for update to authenticated
  using (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('po')));

drop policy if exists "invoices_delete" on storage.objects;
create policy "invoices_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('po')));
