-- خطوة المالية (٢): موافقة المالية بين المدير العام والاعتماد النهائي
alter table public.purchase_requests add column if not exists fin_by uuid references public.profiles(id);
alter table public.purchase_requests add column if not exists fin_at timestamptz;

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
    when p_key = 'finance' then p_role in ('finance')
    when p_key = 'receive' then p_role in ('storekeeper')
    else false
  end
$$;

create or replace function public.guard_pr_update()
returns trigger language plpgsql as $$
begin
  if coalesce(current_setting('app.pr_transition', true), '') <> 'on' and (
       new.status is distinct from old.status or new.requested_by is distinct from old.requested_by
    or new.gm_by is distinct from old.gm_by or new.fin_by is distinct from old.fin_by or new.final_by is distinct from old.final_by
    or new.po_id is distinct from old.po_id or new.number is distinct from old.number) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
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

  elsif p_action in ('fin_approve', 'fin_reject', 'fin_return') then   -- المالية
    if not has_perm('finance') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'gm_approved' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'fin_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'fin_approve' then 'fin_approved' when 'fin_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, fin_by = auth.uid(), fin_at = now(), last_comment = c where id = p_id;

  elsif p_action = 'final_approve' then            -- مدير المشتريات: اعتماد نهائي وإصدار أمر الشراء
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'fin_approved' then raise exception 'INVALID_STATUS'; end if;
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

create or replace function public.pr_event_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  pr record; total numeric; amount text; po record; who uuid := new.user_id;
  link text := '#/requests/' || new.request_id;
  requester uuid[];
begin
  select r.*, coalesce(w.name_ar, '') as wname, coalesce(p.full_name, '') as req_name
    into pr
    from purchase_requests r
    left join warehouses w on w.id = r.warehouse_id
    left join profiles p on p.id = r.requested_by
   where r.id = new.request_id;
  if not found then return new; end if;
  requester := case when pr.requested_by is distinct from who then array[pr.requested_by] else array[]::uuid[] end;
  select sum(quantity * coalesce(unit_price, 0)) into total from purchase_request_lines where request_id = pr.id;
  amount := to_char(coalesce(total, 0), 'FM999,999,999,990.000') || ' د.ك';

  if new.action = 'submit' then
    perform notify_roles(array['purchasing'], who, 'pr_submitted',
      'طلب شراء جديد بانتظار التسعير', 'New purchase request to price',
      pr.number || ' — ' || pr.req_name || case when pr.wname <> '' then ' — ' || pr.wname else '' end, link);

  elsif new.action = 'price' then
    perform notify_roles(array['general_manager'], who, 'pr_priced',
      'طلب شراء بانتظار موافقتك', 'Purchase request awaiting your approval',
      pr.number || ' — ' || amount || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'gm_approve' then
    perform notify_roles(array['finance'], who, 'pr_approved',
      'وافق المدير العام — بانتظار موافقة المالية', 'Approved by GM — awaiting finance approval',
      pr.number || ' — ' || amount, link);

  elsif new.action = 'fin_approve' then
    perform notify_roles(array['purchasing'], who, 'pr_approved',
      'وافقت المالية — بانتظار الاعتماد النهائي', 'Approved by finance — awaiting final approval',
      pr.number || ' — ' || amount, link);
    perform notify_users(requester, 'pr_approved',
      'تمت الموافقة على طلب الشراء', 'Your purchase request was approved', pr.number, link);

  elsif new.action = 'fin_return' then
    perform notify_roles(array['purchasing'], who, 'pr_returned',
      'أعادت المالية الطلب للتعديل', 'Finance returned the request for changes',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'fin_reject' then
    perform notify_roles(array['purchasing'], who, 'pr_rejected',
      'رفضت المالية طلب الشراء', 'Finance rejected the purchase request',
      pr.number || coalesce(' — ' || new.comment, ''), link);
    perform notify_users(requester, 'pr_rejected',
      'رُفض طلب الشراء', 'Your purchase request was rejected',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'gm_return' then
    perform notify_roles(array['purchasing'], who, 'pr_returned',
      'أعاد المدير العام الطلب للتعديل', 'Request returned for changes',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'gm_reject' then
    perform notify_roles(array['purchasing'], who, 'pr_rejected',
      'رفض المدير العام طلب الشراء', 'Purchase request rejected',
      pr.number || coalesce(' — ' || new.comment, ''), link);
    perform notify_users(requester, 'pr_rejected',
      'رُفض طلب الشراء', 'Your purchase request was rejected',
      pr.number || coalesce(' — ' || new.comment, ''), link);

  elsif new.action = 'final_approve' then
    select o.id, o.number, coalesce(s.name, '') as supplier into po
      from purchase_orders o left join suppliers s on s.id = o.supplier_id where o.id = pr.po_id;
    if found then
      perform notify_users(requester, 'po_issued',
        'صدر أمر الشراء لطلبك', 'A purchase order was issued for your request',
        pr.number || ' ← ' || po.number || ' — ' || po.supplier, '#/orders/' || po.id);
      perform notify_roles(array['storekeeper'], who, 'po_issued',
        'أمر شراء جديد — استعد للاستلام', 'New purchase order — prepare to receive',
        po.number || ' — ' || po.supplier || case when pr.wname <> '' then ' — ' || pr.wname else '' end, '#/orders/' || po.id);
    end if;
  end if;
  return new;
end $$;

create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record; cur numeric; keys jsonb;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  -- item/warehouse pairs touched by this order
  select coalesce(jsonb_agg(distinct jsonb_build_array(x.item_id, x.warehouse_id)), '[]'::jsonb) into keys
    from (select item_id, warehouse_id from stock_movements where ref_type in ('po', 'po_delete') and ref_id = p_id
          union select item_id, po.warehouse_id from purchase_order_lines where order_id = p_id) x;

  for r in select item_id, warehouse_id, sum(quantity) q from stock_movements
            where ref_type = 'po' and ref_id = p_id group by item_id, warehouse_id loop
    select quantity into cur from stock where item_id = r.item_id and warehouse_id = r.warehouse_id for update;
    if coalesce(cur, 0) < r.q then raise exception 'INSUFFICIENT_STOCK'; end if;
    update stock set quantity = quantity - r.q, updated_at = now() where item_id = r.item_id and warehouse_id = r.warehouse_id;
  end loop;
  delete from stock_movements where ref_type in ('po', 'po_delete') and ref_id = p_id;

  -- stock lines left at zero with no other movements disappear from the stock page
  delete from stock s
   where s.quantity = 0
     and keys @> jsonb_build_array(jsonb_build_array(s.item_id, s.warehouse_id))
     and not exists (select 1 from stock_movements m where m.item_id = s.item_id and m.warehouse_id = s.warehouse_id);

  if po.request_id is not null then
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = 'fin_approved', po_id = null, final_by = null, final_at = null
     where id = po.request_id and po_id = p_id;
    perform set_config('app.pr_transition', 'off', true);
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    values (po.request_id, 'admin_po_deleted', 'ordered', 'fin_approved', po.number);
  end if;

  delete from purchase_orders where id = p_id;
end $$;
revoke execute on function public.admin_delete_po(bigint) from anon, public;
grant execute on function public.admin_delete_po(bigint) to authenticated;
