-- =====================================================================
--  خصم المورد في تسعير طلب الشراء (مبلغ بالدينار)
--  يُكتب عند التسعير على بنود مورد الطلب، ويراه المدير العام والمالية،
--  وينتقل إلى أمر شراء مورد الطلب عند الاعتماد النهائي.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter table public.purchase_requests add column if not exists discount numeric(14,3) not null default 0;
do $$ begin
  alter table public.purchase_requests add constraint purchase_requests_discount_check check (discount >= 0);
exception when duplicate_object then null; end $$;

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
    -- خصم المورد ينتقل إلى أمر شراء مورد الطلب (أول أمر)
    if coalesce(pr.discount, 0) > 0 then
      if pr.discount > (select round(coalesce(sum(quantity * unit_price), 0), 3) from purchase_order_lines where order_id = po_new) then
        raise exception 'DISCOUNT_OVER_TOTAL';
      end if;
      update purchase_orders set discount = pr.discount where id = po_new;
    end if;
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
