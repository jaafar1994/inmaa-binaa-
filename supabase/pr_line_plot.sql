-- =====================================================================
--  أكثر من قسيمة في طلب شراء واحد (نفس المورد ونفس رقم فاتورة المورد)
--  لكل بند في الطلب قسيمة اختيارية. البند بدون قسيمة يتبع قسيمة الطلب.
--  عند الاعتماد النهائي يصدر أمر شراء لكل (مورد + قسيمة)، وكل أوامر مورد الطلب
--  تحمل نفس رقم الفاتورة وملفها وحالة الدفع، ويُسمح بتكرار رقم الفاتورة بين
--  أوامر الشراء الصادرة من نفس الطلب.
--  الوحدة (إن وُجدت) تنتقل فقط لأمر شراء قسيمة الطلب.
--  خصم المورد يُوزّع على أوامر مورد الطلب بالترتيب ولا يزيد عن إجمالي أي أمر.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_request_lines add column if not exists warehouse_id bigint references public.warehouses(id);
create index if not exists pr_lines_warehouse_idx on public.purchase_request_lines(warehouse_id) where warehouse_id is not null;

-- الوحدة تنتقل لأمر شراء قسيمة الطلب فقط
create or replace function public.direct_unit_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare is_site boolean;
begin
  if tg_op = 'INSERT' and tg_table_name = 'purchase_orders' then
    if new.request_id is not null then
      select case when new.warehouse_id is not distinct from r.warehouse_id then coalesce(new.unit_id, r.unit_id) else new.unit_id end,
             r.direct_unit into new.unit_id, new.direct_unit
        from purchase_requests r where r.id = new.request_id;
    else
      select kind = 'site' into is_site from warehouses where id = new.warehouse_id;
      if is_site then new.direct_unit := true; end if;
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.direct_unit_check() from anon, public, authenticated;

-- أمر الشراء يرث من الطلب الوحدة (لقسيمة الطلب فقط) والنوع، والفاتورة والدفع لأوامر مورد الطلب
create or replace function public.po_inherit_unit()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record;
begin
  if new.request_id is not null then
    select * into pr from purchase_requests where id = new.request_id;
    if new.warehouse_id is not distinct from pr.warehouse_id then
      new.unit_id := coalesce(new.unit_id, pr.unit_id);
    end if;
    new.request_type   := coalesce(new.request_type, pr.request_type);
    if pr.supplier_id is null or new.supplier_id = pr.supplier_id then
      new.invoice_no     := coalesce(new.invoice_no, pr.invoice_no);
      new.invoice_path   := coalesce(new.invoice_path, pr.invoice_path);
      new.invoice_name   := coalesce(new.invoice_name, pr.invoice_name);
      if coalesce(new.invoice_files, '[]'::jsonb) = '[]'::jsonb then new.invoice_files := coalesce(pr.invoice_files, '[]'::jsonb); end if;
      new.payment_method := coalesce(new.payment_method, pr.payment_method);
      new.cheque_no      := coalesce(new.cheque_no, pr.cheque_no);
      new.proof_path     := coalesce(new.proof_path, pr.proof_path);
      new.proof_name     := coalesce(new.proof_name, pr.proof_name);
      if coalesce(new.proof_files, '[]'::jsonb) = '[]'::jsonb then new.proof_files := coalesce(pr.proof_files, '[]'::jsonb); end if;
      if not new.paid and pr.paid then new.paid := true; new.paid_at := pr.paid_at; end if;
    end if;
  end if;
  return new;
end $$;
revoke execute on function public.po_inherit_unit() from anon, public, authenticated;

-- تكرار رقم الفاتورة مسموح بين أوامر الشراء الصادرة من نفس الطلب (قسائم مختلفة)
create or replace function public.invoice_dup(p_supplier bigint, p_no text, p_kind text, p_id bigint, p_request bigint default null)
returns text language plpgsql stable security definer set search_path = public as $$
declare k text := invoice_key(p_no); hit text;
begin
  if k is null or p_supplier is null then return null; end if;
  select o.number into hit from purchase_orders o
   where o.supplier_id = p_supplier and invoice_key(o.invoice_no) = k and o.status <> 'cancelled'
     and not (p_kind = 'po' and o.id = p_id)
     and not (p_kind = 'po' and o.request_id is not distinct from p_request and p_request is not null)
     and not (p_kind = 'pr' and o.request_id is not distinct from p_id and p_id is not null)
   order by o.id limit 1;
  if hit is not null then return hit; end if;
  select r.number into hit from purchase_requests r
   where r.supplier_id = p_supplier and invoice_key(r.invoice_no) = k and r.status not in ('cancelled', 'rejected')
     and not (p_kind = 'pr' and r.id = p_id)
     and not (p_kind = 'po' and r.id is not distinct from p_request and p_request is not null)
   order by r.id limit 1;
  return hit;
end $$;
revoke execute on function public.invoice_dup(bigint, text, text, bigint, bigint) from anon, public;
grant execute on function public.invoice_dup(bigint, text, text, bigint, bigint) to authenticated;

-- تعديل الطلب من مدير النظام: يحفظ مورد وقسيمة كل بند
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
  insert into purchase_request_lines (request_id, item_id, quantity, unit, unit_price, supplier_id, warehouse_id)
  select p_id, (l->>'item_id')::bigint, (l->>'quantity')::numeric, nullif(l->>'unit', ''), nullif(l->>'unit_price', '')::numeric,
         nullif(l->>'supplier_id', '')::bigint, nullif(l->>'warehouse_id', '')::bigint
    from jsonb_array_elements(p_lines) l;

  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, 'admin_edit', pr.status, pr.status, nullif(trim(p_head->>'comment'), ''));
end $$;
revoke execute on function public.admin_update_pr(bigint, jsonb, jsonb) from anon, public;
grant execute on function public.admin_update_pr(bigint, jsonb, jsonb) to authenticated;

-- الموافقات: الاعتماد النهائي يصدر أمر شراء لكل (مورد + قسيمة)
create or replace function public.pr_action(p_id bigint, p_action text, p_comment text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare pr record; nxt pr_status; po_new bigint; po_one bigint; s record; c text := nullif(trim(p_comment), '');
        left_disc numeric; o record;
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
    -- الخصم لا يزيد عن إجمالي بنود مورد الطلب
    if coalesce(pr.discount, 0) > (select round(coalesce(sum(quantity * coalesce(unit_price, 0)), 0), 3) from purchase_request_lines
                                    where request_id = p_id and coalesce(supplier_id, pr.supplier_id) is not distinct from pr.supplier_id) then
      raise exception 'DISCOUNT_OVER_TOTAL';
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

  elsif p_action = 'final_approve' then            -- مدير المشتريات: اعتماد نهائي وإصدار أمر شراء لكل مورد وقسيمة
    if not has_perm('price') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'fin_approved' then raise exception 'INVALID_STATUS'; end if;
    -- مورد الطلب وقسيمة الطلب أولاً، ثم الباقي بترتيب البنود
    for s in select coalesce(l.supplier_id, pr.supplier_id) as sid, coalesce(l.warehouse_id, pr.warehouse_id) as wid
               from purchase_request_lines l where l.request_id = p_id
              group by 1, 2
              order by (coalesce(l.supplier_id, pr.supplier_id) is distinct from pr.supplier_id),
                       (coalesce(l.warehouse_id, pr.warehouse_id) is distinct from pr.warehouse_id), min(l.id) loop
      if s.sid is null then raise exception 'NEED_SUPPLIER'; end if;
      insert into purchase_orders (supplier_id, warehouse_id, request_id, notes, status, approved_by, created_by)
      values (s.sid, s.wid, pr.id, pr.notes, 'approved', pr.gm_by, auth.uid())
      returning id into po_one;
      insert into purchase_order_lines (order_id, item_id, quantity, unit_price, unit)
      select po_one, item_id, quantity, unit_price, unit from purchase_request_lines
       where request_id = p_id and coalesce(supplier_id, pr.supplier_id) = s.sid
         and coalesce(warehouse_id, pr.warehouse_id) = s.wid order by id;
      if po_new is null then po_new := po_one; end if;
    end loop;
    if po_new is null then raise exception 'NEED_LINES'; end if;
    -- خصم المورد يُوزّع على أوامر شراء مورد الطلب بالترتيب (أمر قسيمة الطلب أولاً)
    left_disc := coalesce(pr.discount, 0);
    if left_disc > 0 then
      for o in select po.id, (select round(coalesce(sum(quantity * unit_price), 0), 3) from purchase_order_lines where order_id = po.id) as tot
                 from purchase_orders po
                where po.request_id = p_id and po.supplier_id = (select supplier_id from purchase_orders where id = po_new)
                order by po.id loop
        exit when left_disc <= 0;
        update purchase_orders set discount = least(left_disc, o.tot) where id = o.id;
        left_disc := left_disc - least(left_disc, o.tot);
      end loop;
      if left_disc > 0 then raise exception 'DISCOUNT_OVER_TOTAL'; end if;
    end if;
    nxt := 'ordered';
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, final_by = auth.uid(), final_at = now(), po_id = po_new where id = p_id;

  elsif p_action = 'submit' then                   -- مقدم الطلب: تقديم المسودة
    if pr.status::text <> 'draft' then raise exception 'INVALID_STATUS'; end if;
    if pr.requested_by is distinct from auth.uid() then raise exception 'NOT_ALLOWED'; end if;
    if not exists (select 1 from purchase_request_lines where request_id = p_id) then raise exception 'NEED_LINES'; end if;
    nxt := 'submitted';
    perform set_config('app.pr_transition', 'on', true);
    -- تاريخ الطلب = تاريخ تقديمه
    update purchase_requests set status = nxt, created_at = now() where id = p_id;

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
