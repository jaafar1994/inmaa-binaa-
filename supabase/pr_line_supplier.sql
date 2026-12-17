-- =====================================================================
--  مورد لكل صنف في طلب الشراء
--  في مرحلة التسعير يحدد مدير المشتريات مورداً لكل بند (اختياري).
--  البند بدون مورد يتبع مورد الطلب.
--  عند الاعتماد النهائي يُنشأ أمر شراء منفصل لكل مورد بأصنافه فقط.
--  الفاتورة والدفع المسجّلان على الطلب ينتقلان لأمر شراء مورد الطلب فقط.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_request_lines add column if not exists supplier_id bigint references public.suppliers(id);
create index if not exists pr_lines_supplier_idx on public.purchase_request_lines(supplier_id);

create or replace function public.pr_action(p_id bigint, p_action text, p_comment text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare pr record; nxt pr_status; po_new bigint; po_one bigint; s record; c text := nullif(trim(p_comment), '');
begin
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;

  if p_action = 'price' then                       -- مدير المشتريات: إرسال للمدير العام
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status not in ('submitted', 'returned') then raise exception 'INVALID_STATUS'; end if;
    if not exists (select 1 from purchase_request_lines where request_id = p_id) then raise exception 'NEED_LINES'; end if;
    -- كل بند يحتاج مورداً: مورده الخاص أو مورد الطلب
    if exists (select 1 from purchase_request_lines where request_id = p_id and coalesce(supplier_id, pr.supplier_id) is null) then
      raise exception 'NEED_SUPPLIER';
    end if;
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

  elsif p_action = 'final_approve' then            -- مدير المشتريات: اعتماد نهائي وإصدار أمر شراء لكل مورد
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'fin_approved' then raise exception 'INVALID_STATUS'; end if;
    -- مورد الطلب أولاً، ثم باقي الموردين بترتيب البنود
    for s in select coalesce(l.supplier_id, pr.supplier_id) as sid
               from purchase_request_lines l where l.request_id = p_id
              group by 1
              order by (coalesce(l.supplier_id, pr.supplier_id) is distinct from pr.supplier_id), min(l.id) loop
      if s.sid is null then raise exception 'NEED_SUPPLIER'; end if;
      insert into purchase_orders (supplier_id, warehouse_id, request_id, notes, status, approved_by, created_by)
      values (s.sid, pr.warehouse_id, pr.id, pr.notes, 'approved', pr.gm_by, auth.uid())
      returning id into po_one;
      insert into purchase_order_lines (order_id, item_id, quantity, unit_price, unit)
      select po_one, item_id, quantity, unit_price, unit from purchase_request_lines
       where request_id = p_id and coalesce(supplier_id, pr.supplier_id) = s.sid order by id;
      if po_new is null then po_new := po_one; end if;
    end loop;
    if po_new is null then raise exception 'NEED_LINES'; end if;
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
revoke execute on function public.pr_action(bigint, text, text) from anon, public;
grant execute on function public.pr_action(bigint, text, text) to authenticated;

-- أمر الشراء يرث من الطلب الوحدة والنوع، والفاتورة والدفع لأمر مورد الطلب فقط
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if new.request_id is not null then
    select * into pr from purchase_requests where id = new.request_id;
    new.unit_id        := coalesce(new.unit_id, pr.unit_id);
    new.request_type   := coalesce(new.request_type, pr.request_type);
    if pr.supplier_id is null or new.supplier_id = pr.supplier_id then
      new.invoice_no     := coalesce(new.invoice_no, pr.invoice_no);
      new.invoice_path   := coalesce(new.invoice_path, pr.invoice_path);
      new.invoice_name   := coalesce(new.invoice_name, pr.invoice_name);
      new.payment_method := coalesce(new.payment_method, pr.payment_method);
      new.cheque_no      := coalesce(new.cheque_no, pr.cheque_no);
      new.proof_path     := coalesce(new.proof_path, pr.proof_path);
      new.proof_name     := coalesce(new.proof_name, pr.proof_name);
      if not new.paid and pr.paid then new.paid := true; new.paid_at := pr.paid_at; end if;
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.po_inherit_unit() from anon, public, authenticated;

-- تعديل الطلب من مدير النظام: يحفظ مورد كل بند
create or replace function public.admin_update_pr(p_id bigint, p_head jsonb, p_lines jsonb)
returns void language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;
  if jsonb_array_length(coalesce(p_lines, '[]')) = 0 then raise exception 'NEED_LINES'; end if;

  update purchase_requests set
    warehouse_id = (p_head->>'warehouse_id')::bigint,
    unit_id      = nullif(p_head->>'unit_id', '')::bigint,
    supplier_id  = nullif(p_head->>'supplier_id', '')::bigint,
    needed_by    = nullif(p_head->>'needed_by', '')::date,
    notes        = nullif(trim(p_head->>'notes'), '')
  where id = p_id;

  delete from purchase_request_lines where request_id = p_id;
  insert into purchase_request_lines (request_id, item_id, quantity, unit, unit_price, supplier_id)
  select p_id, (l->>'item_id')::bigint, (l->>'quantity')::numeric, nullif(l->>'unit', ''), nullif(l->>'unit_price', '')::numeric,
         nullif(l->>'supplier_id', '')::bigint
    from jsonb_array_elements(p_lines) l;

  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, 'admin_edit', pr.status, pr.status, nullif(trim(p_head->>'comment'), ''));
end $$;
revoke execute on function public.admin_update_pr(bigint, jsonb, jsonb) from anon, public;
grant execute on function public.admin_update_pr(bigint, jsonb, jsonb) to authenticated;

-- حذف أمر الشراء (المدير): إذا بقي للطلب أوامر شراء أخرى (موردون آخرون) يبقى الطلب "صدر أمر الشراء"
create or replace function public.admin_delete_po(p_id bigint)
returns void language plpgsql security definer set search_path = public as $$
declare po record; r record; cur numeric; keys jsonb; other bigint;
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found then raise exception 'PO not found'; end if;

  select coalesce(jsonb_agg(distinct jsonb_build_array(x.item_id, x.warehouse_id)), '[]'::jsonb) into keys
    from (select item_id, warehouse_id from stock_movements where ref_type in ('po', 'po_delete', 'po_return', 'po_unit') and ref_id = p_id
          union select item_id, po.warehouse_id from purchase_order_lines where order_id = p_id) x;

  for r in select item_id, warehouse_id, sum(quantity) q from stock_movements
            where ref_type in ('po', 'po_return', 'po_unit') and ref_id = p_id group by item_id, warehouse_id loop
    select quantity into cur from stock where item_id = r.item_id and warehouse_id = r.warehouse_id for update;
    if coalesce(cur, 0) < r.q then raise exception 'INSUFFICIENT_STOCK'; end if;
    update stock set quantity = quantity - r.q, updated_at = now() where item_id = r.item_id and warehouse_id = r.warehouse_id;
  end loop;
  delete from stock_movements where ref_type in ('po', 'po_delete', 'po_return', 'po_unit') and ref_id = p_id;

  delete from stock s
   where s.quantity = 0
     and keys @> jsonb_build_array(jsonb_build_array(s.item_id, s.warehouse_id))
     and not exists (select 1 from stock_movements m where m.item_id = s.item_id and m.warehouse_id = s.warehouse_id);

  if po.request_id is not null then
    select id into other from purchase_orders where request_id = po.request_id and id <> p_id order by id limit 1;
    perform set_config('app.pr_transition', 'on', true);
    if other is null then
      update purchase_requests set status = 'fin_approved', po_id = null, final_by = null, final_at = null
       where id = po.request_id and po_id = p_id;
    else
      update purchase_requests set po_id = other where id = po.request_id and po_id = p_id;
    end if;
    perform set_config('app.pr_transition', 'off', true);
    insert into purchase_request_events (request_id, action, from_status, to_status, comment)
    values (po.request_id, 'admin_po_deleted', 'ordered', case when other is null then 'fin_approved' else 'ordered' end::pr_status, po.number);
  end if;

  delete from purchase_orders where id = p_id;
end $$;
revoke execute on function public.admin_delete_po(bigint) from anon, public;
grant execute on function public.admin_delete_po(bigint) to authenticated;
