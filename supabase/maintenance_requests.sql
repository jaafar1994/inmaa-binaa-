-- =====================================================================
--  فصل طلبات الصيانة عن طلبات المقاولات
--  • طلبات المقاولات: نفس المراحل ونفس الصلاحيات الحالية (pr, see_all_pr, price, gm, finance).
--  • طلبات الصيانة: بند مستقل وصلاحيات مستقلة، والمراحل:
--      مقدم الطلب ← مسؤول مشتريات الصيانة (التسعير) ← مسؤول العقار ← المدير العام ← المالية
--      ← مسؤول مشتريات الصيانة (الاعتماد النهائي وإصدار أمر الشراء)
--  • دور جديد: مسؤول مشتريات الصيانة (maint_purchasing)، وحالة جديدة prop_approved (وافق مسؤول العقار).
--  • صلاحيات الصيانة: view_mrequests, mpr, see_all_mpr, mprice, mprop, mgm, mfinance
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
alter type app_role  add value if not exists 'maint_purchasing';
alter type pr_status add value if not exists 'prop_approved' after 'priced';

alter table public.purchase_requests add column if not exists prop_by uuid references public.profiles(id);
alter table public.purchase_requests add column if not exists prop_at timestamptz;

-- ---------------------------------------------------------------------
--  الصلاحيات الافتراضية للأدوار (نفس القواعد في js/app.js → permDefault)
-- ---------------------------------------------------------------------
create or replace function public.role_perm_default(p_role text, p_key text)
returns boolean language sql immutable as $$
  select case
    when p_role = 'admin' then true
    when p_key like 'view\_%' then true
    when p_key like '%\_edit' then public.role_perm_default(p_role, left(p_key, -5))
    when p_key = 'see_all_pr' then p_role <> 'requester'
    when p_key = 'see_all_mpr' then p_role <> 'requester'
    when p_key = 'warehouses' then p_role in ('storekeeper')
    when p_key in ('buildings', 'items', 'categories') then p_role in ('storekeeper', 'purchasing')
    when p_key in ('suppliers', 'price', 'po', 'rfq', 'pr_store') then p_role in ('purchasing')
    when p_key = 'move' then p_role in ('storekeeper')
    when p_key = 'pr' then p_role in ('purchasing', 'storekeeper', 'requester')
    when p_key in ('gm', 'approve') then p_role in ('general_manager')
    when p_key = 'finance' then p_role in ('finance')
    when p_key = 'receive' then p_role in ('storekeeper')
    -- طلبات الصيانة
    when p_key = 'mpr' then p_role in ('maint_purchasing', 'requester')
    when p_key = 'mprice' then p_role in ('maint_purchasing')
    when p_key = 'mprop' then p_role in ('property_officer')
    when p_key = 'mgm' then p_role in ('general_manager')
    when p_key = 'mfinance' then p_role in ('finance')
    else false
  end
$$;

-- صلاحية حساب معيّن (لإرسال الإشعارات حسب الصلاحية)
create or replace function public.user_perm(p_uid uuid, p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select case when p.role::text = 'admin' then true
                else coalesce((p.perms ->> p_key)::boolean,
                              case when p_key like '%\_edit' then (p.perms ->> left(p_key, -5))::boolean end,
                              public.role_perm_default(p.role::text, p_key)) end
      from public.profiles p where p.id = p_uid and p.active), false)
$$;
revoke execute on function public.user_perm(uuid, text) from anon, public, authenticated;

-- مفتاح الصلاحية حسب نوع الطلب: الصيانة لها مفاتيحها الخاصة
create or replace function public.pr_key(p_type text, p_key text)
returns text language sql immutable as $$
  select case when p_type = 'maintenance' then case p_key
      when 'pr' then 'mpr' when 'see_all_pr' then 'see_all_mpr' when 'price' then 'mprice'
      when 'gm' then 'mgm' when 'finance' then 'mfinance' else p_key end
    else p_key end
$$;
create or replace function public.pr_perm(p_type text, p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select public.has_perm(public.pr_key(p_type, p_key))
$$;
revoke execute on function public.pr_perm(text, text) from anon, public;
grant execute on function public.pr_perm(text, text) to authenticated;

-- ---------------------------------------------------------------------
--  الرؤية والتعديل والإضافة حسب نوع الطلب
-- ---------------------------------------------------------------------
create or replace function public.can_see_pr(p_requested_by uuid, p_type text)
returns boolean language sql stable security definer set search_path = public as $$
  select my_role() is not null and (public.pr_perm(p_type, 'see_all_pr') or p_requested_by = auth.uid())
$$;
revoke execute on function public.can_see_pr(uuid, text) from anon, public;
grant execute on function public.can_see_pr(uuid, text) to authenticated;

create or replace function public.can_edit_pr(p_id bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from purchase_requests r where r.id = p_id and (
           (r.status::text in ('draft', 'submitted') and r.requested_by = auth.uid())
        or (r.status::text in ('submitted', 'returned') and public.pr_perm(r.request_type, 'price'))))
$$;

drop policy if exists "pr_read" on public.purchase_requests;
create policy "pr_read" on public.purchase_requests for select to authenticated
  using (public.can_see_pr(requested_by, request_type) and (public.wh_ok(warehouse_id) or requested_by = auth.uid())
         and (status::text <> 'draft' or requested_by = auth.uid()));

drop policy if exists "prl_read" on public.purchase_request_lines;
create policy "prl_read" on public.purchase_request_lines for select to authenticated
  using (exists (select 1 from public.purchase_requests r
                  where r.id = purchase_request_lines.request_id and public.can_see_pr(r.requested_by, r.request_type)));

drop policy if exists "pre_read" on public.purchase_request_events;
create policy "pre_read" on public.purchase_request_events for select to authenticated
  using (exists (select 1 from public.purchase_requests r
                  where r.id = purchase_request_events.request_id and public.can_see_pr(r.requested_by, r.request_type)));

drop policy if exists "pr_insert" on public.purchase_requests;
create policy "pr_insert" on public.purchase_requests for insert to authenticated
  with check ((public.pr_perm(request_type, 'pr') or public.has_perm('pr_store'))
              and status::text in ('submitted', 'draft') and requested_by = auth.uid());

create or replace function public.pr_store_check()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null then return new; end if;
  if new.direct_unit and not pr_perm(new.request_type, 'pr') then raise exception 'NOT_ALLOWED'; end if;
  if not new.direct_unit and not (has_perm('pr_store') or pr_perm(new.request_type, 'price')) then raise exception 'NOT_ALLOWED'; end if;
  return new;
end $$;

-- لا تتغيّر الحالة أو الموافقات إلا عبر pr_action، ونوع الطلب لا يغيّره إلا صاحب المسودة (بصلاحية النوع الجديد) أو المدير
create or replace function public.guard_pr_update()
returns trigger language plpgsql as $$
begin
  if coalesce(current_setting('app.pr_transition', true), '') <> 'on' and (
       new.status is distinct from old.status or new.requested_by is distinct from old.requested_by
    or new.gm_by is distinct from old.gm_by or new.fin_by is distinct from old.fin_by or new.final_by is distinct from old.final_by
    or new.prop_by is distinct from old.prop_by
    or new.po_id is distinct from old.po_id or new.number is distinct from old.number
    or (new.request_type is distinct from old.request_type
        and (old.status::text <> 'draft' or not public.pr_perm(new.request_type, 'pr')))) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;

-- المدير: تغيير نوع الطلب (لا يُغيَّر أثناء مراحل الموافقة لأن لكل نوع مراحله)
create or replace function public.admin_set_request_type(p_kind text, p_id bigint, p_type text)
returns void language plpgsql security definer set search_path = public as $$
begin
  if not has_role(array['admin']::text[]) then raise exception 'NOT_ALLOWED'; end if;
  if p_kind = 'pr' then
    if exists (select 1 from purchase_requests where id = p_id
                and status::text in ('priced', 'prop_approved', 'gm_approved', 'fin_approved')
                and request_type is distinct from nullif(p_type, '')) then
      raise exception 'INVALID_STATUS';
    end if;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set request_type = nullif(p_type, '') where id = p_id;
    perform set_config('app.pr_transition', 'off', true);
  elsif p_kind = 'po' then update purchase_orders set request_type = nullif(p_type, '') where id = p_id;
  end if;
end $$;
revoke execute on function public.admin_set_request_type(text, bigint, text) from anon, public;
grant execute on function public.admin_set_request_type(text, bigint, text) to authenticated;

-- ---------------------------------------------------------------------
--  دورة الموافقات
-- ---------------------------------------------------------------------
create or replace function public.pr_action(p_id bigint, p_action text, p_comment text default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare pr record; nxt pr_status; po_new bigint; po_one bigint; s record; c text := nullif(trim(p_comment), '');
  maint boolean; gm_from text;
begin
  select * into pr from purchase_requests where id = p_id for update;
  if not found then raise exception 'PR not found'; end if;
  maint := pr.request_type is not distinct from 'maintenance';

  if p_action = 'price' then                       -- المشتريات: إرسال للمرحلة التالية (المدير العام، أو مسؤول العقار للصيانة)
    if not pr_perm(pr.request_type, 'price') then raise exception 'NOT_ALLOWED'; end if;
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

  elsif p_action in ('prop_approve', 'prop_reject', 'prop_return') then   -- مسؤول العقار (طلبات الصيانة)
    if not maint then raise exception 'INVALID_STATUS'; end if;
    if not has_perm('mprop') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'priced' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'prop_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'prop_approve' then 'prop_approved' when 'prop_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, prop_by = auth.uid(), prop_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('gm_approve', 'gm_reject', 'gm_return') then   -- المدير العام
    if not pr_perm(pr.request_type, 'gm') then raise exception 'NOT_ALLOWED'; end if;
    gm_from := case when maint then 'prop_approved' else 'priced' end;
    if pr.status::text <> gm_from then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'gm_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'gm_approve' then 'gm_approved' when 'gm_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, gm_by = auth.uid(), gm_at = now(), last_comment = c where id = p_id;

  elsif p_action in ('fin_approve', 'fin_reject', 'fin_return') then   -- المالية
    if not pr_perm(pr.request_type, 'finance') then raise exception 'NOT_ALLOWED'; end if;
    if pr.status <> 'gm_approved' then raise exception 'INVALID_STATUS'; end if;
    if p_action <> 'fin_approve' and c is null then raise exception 'NEED_COMMENT'; end if;
    nxt := case p_action when 'fin_approve' then 'fin_approved' when 'fin_reject' then 'rejected' else 'returned' end;
    perform set_config('app.pr_transition', 'on', true);
    update purchase_requests set status = nxt, fin_by = auth.uid(), fin_at = now(), last_comment = c where id = p_id;

  elsif p_action = 'final_approve' then            -- المشتريات: اعتماد نهائي وإصدار أمر شراء لكل مورد
    if not pr_perm(pr.request_type, 'price') then raise exception 'NOT_ALLOWED'; end if;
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

-- ---------------------------------------------------------------------
--  الإشعارات: طلبات الصيانة تصل لأصحاب صلاحية المرحلة (لا الدور)
-- ---------------------------------------------------------------------
create or replace function public.notify_perm(p_key text, p_exclude uuid, p_kind text, p_title_ar text, p_title_en text, p_body text, p_link text)
returns void language plpgsql security definer set search_path = public as $$
declare targets uuid[];
begin
  select array_agg(id) into targets from profiles
   where active and role::text <> 'admin' and public.user_perm(id, p_key) and id is distinct from p_exclude;
  if targets is null then
    select array_agg(id) into targets from profiles
     where active and role::text = 'admin' and id is distinct from p_exclude;
  end if;
  if targets is not null then
    perform notify_users(targets, p_kind, p_title_ar, p_title_en, p_body, p_link);
  end if;
end $$;
revoke execute on function public.notify_perm(text, uuid, text, text, text, text, text) from public, anon, authenticated;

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
  -- القيمة بعد خصم المورد، مع ذكر الخصم إن وُجد
  amount := to_char(coalesce(total, 0) - coalesce(pr.discount, 0), 'FM999,999,999,990.000') || ' د.ك'
    || case when coalesce(pr.discount, 0) > 0 then ' (بعد خصم ' || to_char(pr.discount, 'FM999,999,999,990.000') || ' د.ك)' else '' end;

  -- ===== طلبات الصيانة =====
  if pr.request_type is not distinct from 'maintenance' then
    link := '#/mrequests/' || new.request_id;
    if new.action = 'submit' then
      perform notify_perm('mprice', who, 'pr_submitted',
        'طلب صيانة جديد بانتظار التسعير', 'New maintenance request to price',
        pr.number || ' — ' || pr.req_name || case when pr.wname <> '' then ' — ' || pr.wname else '' end, link);
    elsif new.action = 'price' then
      perform notify_perm('mprop', who, 'pr_priced',
        'طلب صيانة بانتظار موافقتك', 'Maintenance request awaiting your approval',
        pr.number || ' — ' || amount || coalesce(' — ' || new.comment, ''), link);
    elsif new.action = 'prop_approve' then
      perform notify_perm('mgm', who, 'pr_approved',
        'وافق مسؤول العقار — طلب صيانة بانتظار موافقتك', 'Approved by property officer — awaiting your approval',
        pr.number || ' — ' || amount, link);
    elsif new.action = 'gm_approve' then
      perform notify_perm('mfinance', who, 'pr_approved',
        'وافق المدير العام — طلب صيانة بانتظار موافقة المالية', 'Approved by GM — awaiting finance approval',
        pr.number || ' — ' || amount, link);
    elsif new.action = 'fin_approve' then
      perform notify_perm('mprice', who, 'pr_approved',
        'وافقت المالية — طلب صيانة بانتظار الاعتماد النهائي', 'Approved by finance — awaiting final approval',
        pr.number || ' — ' || amount, link);
      perform notify_users(requester, 'pr_approved',
        'تمت الموافقة على طلب الصيانة', 'Your maintenance request was approved', pr.number, link);
    elsif new.action in ('prop_return', 'gm_return', 'fin_return') then
      perform notify_perm('mprice', who, 'pr_returned',
        case new.action when 'prop_return' then 'أعاد مسؤول العقار طلب الصيانة للتعديل'
                        when 'gm_return' then 'أعاد المدير العام طلب الصيانة للتعديل'
                        else 'أعادت المالية طلب الصيانة للتعديل' end,
        'Maintenance request returned for changes',
        pr.number || coalesce(' — ' || new.comment, ''), link);
    elsif new.action in ('prop_reject', 'gm_reject', 'fin_reject') then
      perform notify_perm('mprice', who, 'pr_rejected',
        case new.action when 'prop_reject' then 'رفض مسؤول العقار طلب الصيانة'
                        when 'gm_reject' then 'رفض المدير العام طلب الصيانة'
                        else 'رفضت المالية طلب الصيانة' end,
        'Maintenance request rejected',
        pr.number || coalesce(' — ' || new.comment, ''), link);
      perform notify_users(requester, 'pr_rejected',
        'رُفض طلب الصيانة', 'Your maintenance request was rejected',
        pr.number || coalesce(' — ' || new.comment, ''), link);
    elsif new.action = 'final_approve' then
      select o.id, o.number, coalesce(s.name, '') as supplier into po
        from purchase_orders o left join suppliers s on s.id = o.supplier_id where o.id = pr.po_id;
      if found then
        perform notify_users(requester, 'po_issued',
          'صدر أمر الشراء لطلب الصيانة', 'A purchase order was issued for your maintenance request',
          pr.number || ' ← ' || po.number || ' — ' || po.supplier, '#/orders/' || po.id);
        perform notify_roles(array['storekeeper'], who, 'po_issued',
          'أمر شراء جديد — استعد للاستلام', 'New purchase order — prepare to receive',
          po.number || ' — ' || po.supplier || case when pr.wname <> '' then ' — ' || pr.wname else '' end, '#/orders/' || po.id);
      end if;
    end if;
    return new;
  end if;

  -- ===== طلبات المقاولات (كما هي) =====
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

-- ---------------------------------------------------------------------
--  التذكير: يصل لصاحب المرحلة الحالية حسب نوع الطلب
-- ---------------------------------------------------------------------
create or replace function public.pr_remind(p_id bigint, p_note text default null)
returns integer language plpgsql security definer set search_path = public as $$
declare
  r record; roles text[]; pkey text; title_ar text; title_en text; since timestamptz;
  days int; wait_txt text; me text; note text := nullif(btrim(coalesce(p_note, '')), '');
  targets uuid[]; maint boolean; link text;
begin
  if my_role() is null then raise exception 'NOT_ALLOWED'; end if;
  select * into r from purchase_requests where id = p_id;
  if not found then raise exception 'NOT_ALLOWED'; end if;
  -- نفس شرط رؤية الطلب
  if not (can_see_pr(r.requested_by, r.request_type) and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())) then
    raise exception 'NOT_ALLOWED';
  end if;
  maint := r.request_type is not distinct from 'maintenance';
  link := case when maint then '#/mrequests/' else '#/requests/' end || p_id;

  if maint then
    case r.status::text
      when 'submitted' then pkey := 'mprice';
        title_ar := 'تذكير: طلب صيانة بانتظار التسعير'; title_en := 'Reminder: maintenance request waiting for pricing';
      when 'returned' then pkey := 'mprice';
        title_ar := 'تذكير: طلب صيانة مُعاد بانتظار التعديل'; title_en := 'Reminder: returned request waiting for changes';
      when 'priced' then pkey := 'mprop';
        title_ar := 'تذكير: طلب صيانة بانتظار موافقة مسؤول العقار'; title_en := 'Reminder: maintenance request awaiting property officer';
      when 'prop_approved' then pkey := 'mgm';
        title_ar := 'تذكير: طلب صيانة بانتظار موافقتك'; title_en := 'Reminder: maintenance request awaiting your approval';
      when 'gm_approved' then pkey := 'mfinance';
        title_ar := 'تذكير: طلب صيانة بانتظار موافقة المالية'; title_en := 'Reminder: maintenance request awaiting finance approval';
      when 'fin_approved' then pkey := 'mprice';
        title_ar := 'تذكير: طلب صيانة بانتظار الاعتماد النهائي'; title_en := 'Reminder: maintenance request awaiting final approval';
      else raise exception 'INVALID_STATUS';
    end case;
  else
    case r.status::text
      when 'submitted' then roles := array['purchasing'];
        title_ar := 'تذكير: طلب شراء بانتظار التسعير'; title_en := 'Reminder: purchase request waiting for pricing';
      when 'returned' then roles := array['purchasing'];
        title_ar := 'تذكير: طلب شراء مُعاد بانتظار التعديل'; title_en := 'Reminder: returned request waiting for changes';
      when 'priced' then roles := array['general_manager'];
        title_ar := 'تذكير: طلب شراء بانتظار موافقتك'; title_en := 'Reminder: purchase request awaiting your approval';
      when 'gm_approved' then roles := array['finance'];
        title_ar := 'تذكير: طلب شراء بانتظار موافقة المالية'; title_en := 'Reminder: purchase request awaiting finance approval';
      when 'fin_approved' then roles := array['purchasing'];
        title_ar := 'تذكير: طلب شراء بانتظار الاعتماد النهائي'; title_en := 'Reminder: purchase request awaiting final approval';
      else raise exception 'INVALID_STATUS';
    end case;
  end if;

  -- مرة واحدة كل ساعة لنفس الطلب
  if exists (select 1 from purchase_request_events
              where request_id = p_id and action = 'remind' and created_at > now() - interval '1 hour') then
    raise exception 'REMIND_TOO_SOON';
  end if;

  -- منذ متى ينتظر الطلب في مرحلته الحالية
  select max(created_at) into since from purchase_request_events
   where request_id = p_id and action not in ('remind', 'admin_edit');
  since := coalesce(since, r.created_at);
  days := floor(extract(epoch from now() - since) / 86400);
  wait_txt := 'ينتظر منذ ' || case when days < 1 then 'اليوم' when days = 1 then 'يوم' when days = 2 then 'يومين'
                                     when days <= 10 then days || ' أيام' else days || ' يوماً' end;

  select coalesce(full_name, '') into me from profiles where id = auth.uid();

  if maint then
    select array_agg(id) into targets from profiles
     where active and role::text <> 'admin' and public.user_perm(id, pkey) and id is distinct from auth.uid();
  else
    select array_agg(id) into targets from profiles
     where active and role::text = any(roles) and id is distinct from auth.uid();
  end if;
  if targets is null then
    select array_agg(id) into targets from profiles
     where active and role::text = 'admin' and id is distinct from auth.uid();
  end if;
  if targets is null then return 0; end if;

  perform notify_users(targets, 'pr_remind', title_ar, title_en,
    r.number || ' — ' || wait_txt || ' — من ' || me || coalesce(' — ' || note, ''), link);

  -- يُسجَّل في سجل الموافقات (لا يغيّر الحالة)
  insert into purchase_request_events (request_id, action, from_status, to_status, comment)
  values (p_id, 'remind', null, null, note);

  return coalesce(array_length(targets, 1), 0);
end $$;
revoke execute on function public.pr_remind(bigint, text) from anon, public;
grant execute on function public.pr_remind(bigint, text) to authenticated;

-- ---------------------------------------------------------------------
--  مسؤول مشتريات الصيانة: الفواتير والدفع وإضافة الأصناف والوحدات مثل مدير المشتريات
-- ---------------------------------------------------------------------
do $$
declare f text; d text;
begin
  foreach f in array array['public.set_payment(text,bigint,text,text,boolean)', 'public.set_payment_proof(text,bigint,text,text)',
                           'public.edit_payment_proof(text,bigint,text,text,text)', 'public.edit_invoice_files(text,bigint,text,text,text)'] loop
    d := pg_get_functiondef(f::regprocedure);
    if position('has_perm(''mprice'')' in d) = 0 then
      execute replace(d, 'has_perm(''price'') or has_perm(''po'')', 'has_perm(''price'') or has_perm(''mprice'') or has_perm(''po'')');
    end if;
  end loop;
  foreach f in array array['public.quick_add_item(text,text,text)', 'public.add_measure_unit(text)'] loop
    d := pg_get_functiondef(f::regprocedure);
    if position('has_perm(''mpr'')' in d) = 0 then
      execute replace(d, 'public.has_perm(''pr'') or', 'public.has_perm(''pr'') or public.has_perm(''mpr'') or public.has_perm(''mprice'') or');
    end if;
  end loop;
end $$;

drop policy if exists "invoices_update" on storage.objects;
create policy "invoices_update" on storage.objects for update to authenticated
  using (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('mprice') or public.has_perm('po')));
drop policy if exists "invoices_delete" on storage.objects;
create policy "invoices_delete" on storage.objects for delete to authenticated
  using (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('mprice') or public.has_perm('po')));
drop policy if exists "invoices_insert" on storage.objects;
create policy "invoices_insert" on storage.objects for insert to authenticated
  with check (bucket_id = 'invoices' and (public.has_perm('price') or public.has_perm('mprice') or public.has_perm('po')
    or (name like 'warranty/%' and public.has_perm('buildings'))
    or (name like 'po_pdf/%' and (public.has_perm('receive') or public.has_perm('move')))
    or (name like 'rfq_pdf/%' and public.has_perm('rfq'))
    or (name like 'proof/sup/%' and public.can_supplier_balance())));

drop policy if exists "si_insert" on public.supplier_items;
create policy "si_insert" on public.supplier_items for insert to authenticated
  with check (public.has_perm('suppliers') or public.has_perm('po') or public.has_perm('price') or public.has_perm('mprice'));
drop policy if exists "si_update" on public.supplier_items;
create policy "si_update" on public.supplier_items for update to authenticated
  using (public.has_perm('suppliers_edit') or public.has_perm('po') or public.has_perm('price') or public.has_perm('mprice'))
  with check (public.has_perm('suppliers_edit') or public.has_perm('po') or public.has_perm('price') or public.has_perm('mprice'));
drop policy if exists "si_delete" on public.supplier_items;
create policy "si_delete" on public.supplier_items for delete to authenticated
  using (public.has_perm('suppliers_edit') or public.has_perm('po') or public.has_perm('price') or public.has_perm('mprice'));

-- ---------------------------------------------------------------------
--  ربط نظام التكاليف: صندوق الموافقات فيه لطلبات المقاولات فقط (مراحل الصيانة من الموقع)
-- ---------------------------------------------------------------------
do $$
declare d text;
begin
  d := pg_get_functiondef('public.costing_pr_inbox(text,text,text)'::regprocedure);
  if position('maintenance' in d) = 0 then
    execute replace(d, 'where public.can_see_pr(r.requested_by) and',
                       'where r.request_type is distinct from ''maintenance'' and public.can_see_pr(r.requested_by) and');
  end if;
end $$;

-- ---------------------------------------------------------------------
--  الأسماء بالعربي في النسخة الأسبوعية
-- ---------------------------------------------------------------------
do $$
declare d text;
begin
  d := pg_get_functiondef('public.bk_lbl(text,text)'::regprocedure);
  if position('''prop_approved''' in d) = 0 then
    d := replace(d, 'when ''fin_approved'' then ''بانتظار الاعتماد النهائي''',
                    'when ''fin_approved'' then ''بانتظار الاعتماد النهائي'' when ''prop_approved'' then ''وافق مسؤول العقار''');
    d := replace(d, 'when ''property_officer'' then ''مسؤول العقار''',
                    'when ''property_officer'' then ''مسؤول العقار'' when ''maint_purchasing'' then ''مسؤول مشتريات الصيانة''');
    d := replace(d, 'when ''fin_approve'' then ''وافقت المالية''',
                    'when ''fin_approve'' then ''وافقت المالية'' when ''prop_approve'' then ''وافق مسؤول العقار'' when ''prop_reject'' then ''رفض مسؤول العقار الطلب'' when ''prop_return'' then ''أعاد مسؤول العقار الطلب للتعديل''');
    execute d;
  end if;
end $$;
