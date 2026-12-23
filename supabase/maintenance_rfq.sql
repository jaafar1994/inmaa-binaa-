-- =====================================================================
--  طلب عرض سعر للصيانة
--  • طلب عرض السعر من نوع «صيانة» يتبع صلاحيات الصيانة: يقدّمه من له mpr، ويراه من له see_all_mpr،
--    ويرسله ويسعّره ويختار الفائز مسؤول مشتريات الصيانة (mprice). العرض الفائز يصير طلب صيانة برقم MNT وبمراحل الصيانة.
--  • طلبات المقاولات (وما لا نوع له) تبقى بصلاحياتها نفسها: pr و see_all_pr و rfq.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد rfq_link.sql
-- =====================================================================
create or replace function public.pr_key(p_type text, p_key text)
returns text language sql immutable as $$
  select case when p_type = 'maintenance' then case p_key
      when 'pr' then 'mpr' when 'see_all_pr' then 'see_all_mpr' when 'price' then 'mprice' when 'rfq' then 'mprice'
      when 'gm' then 'mgm' when 'finance' then 'mfinance' else p_key end
    else p_key end
$$;

-- هل يدير المستخدم عروض هذا الطلب؟ (حسب نوعه)
create or replace function public.rfq_can(p_rfq bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from rfqs r where r.id = p_rfq and pr_perm(r.request_type, 'rfq'))
$$;
revoke execute on function public.rfq_can(bigint) from anon, public;
grant execute on function public.rfq_can(bigint) to authenticated;

drop policy if exists "rfq_read" on public.rfqs;
create policy "rfq_read" on public.rfqs for select to authenticated
  using ((public.pr_perm(request_type, 'rfq') or public.can_see_pr(created_by, request_type)) and (public.wh_ok(warehouse_id) or created_by = auth.uid()));
drop policy if exists "rfq_insert" on public.rfqs;
create policy "rfq_insert" on public.rfqs for insert to authenticated
  with check ((public.pr_perm(request_type, 'pr') or public.pr_perm(request_type, 'rfq')) and created_by = auth.uid() and status = 'open' and public.wh_ok(warehouse_id));
drop policy if exists "rfq_update" on public.rfqs;
create policy "rfq_update" on public.rfqs for update to authenticated
  using (public.pr_perm(request_type, 'rfq') or public.rfq_owner_can_edit(id))
  with check (public.pr_perm(request_type, 'rfq') or public.pr_perm(request_type, 'pr'));
drop policy if exists "rfq_delete" on public.rfqs;
create policy "rfq_delete" on public.rfqs for delete to authenticated
  using (public.pr_perm(request_type, 'rfq') or public.has_perm('delete') or public.rfq_owner_can_edit(id));

drop policy if exists "rfq_read" on public.rfq_lines;
create policy "rfq_read" on public.rfq_lines for select to authenticated
  using (exists (select 1 from public.rfqs r where r.id = rfq_id and (public.pr_perm(r.request_type, 'rfq') or public.can_see_pr(r.created_by, r.request_type))));
drop policy if exists "rfq_write" on public.rfq_lines;
create policy "rfq_write" on public.rfq_lines for all to authenticated
  using (public.rfq_can(rfq_id) or public.rfq_owner_can_edit(rfq_id))
  with check (public.rfq_can(rfq_id) or public.rfq_owner_can_edit(rfq_id));

drop policy if exists "rfq_read" on public.rfq_suppliers;
create policy "rfq_read" on public.rfq_suppliers for select to authenticated
  using (exists (select 1 from public.rfqs r where r.id = rfq_id and (public.pr_perm(r.request_type, 'rfq') or public.can_see_pr(r.created_by, r.request_type))));
drop policy if exists "rfq_write" on public.rfq_suppliers;
create policy "rfq_write" on public.rfq_suppliers for all to authenticated
  using (public.rfq_can(rfq_id)) with check (public.rfq_can(rfq_id));

drop policy if exists "rfq_read" on public.rfq_quotes;
create policy "rfq_read" on public.rfq_quotes for select to authenticated
  using (exists (select 1 from public.rfq_suppliers s join public.rfqs r on r.id = s.rfq_id
                 where s.id = rfq_supplier_id and (public.pr_perm(r.request_type, 'rfq') or public.can_see_pr(r.created_by, r.request_type))));
drop policy if exists "rfq_write" on public.rfq_quotes;
create policy "rfq_write" on public.rfq_quotes for all to authenticated
  using (exists (select 1 from public.rfq_suppliers s where s.id = rfq_supplier_id and public.rfq_can(s.rfq_id)))
  with check (exists (select 1 from public.rfq_suppliers s where s.id = rfq_supplier_id and public.rfq_can(s.rfq_id)));

drop policy if exists "rfq_links_read" on public.rfq_links;
create policy "rfq_links_read" on public.rfq_links for select to authenticated
  using (exists (select 1 from public.rfq_suppliers s join public.rfqs q on q.id = s.rfq_id
                 where s.id = rfq_supplier_id and public.pr_perm(q.request_type, 'rfq')));

-- الإشعارات: طلب عرض سعر للصيانة يصل لمسؤول مشتريات الصيانة
create or replace function public.rfq_notify()
returns trigger language plpgsql security definer set search_path = public as $$
declare who text; wname text; sup text; v_body text;
begin
  if tg_op = 'INSERT' then
    select coalesce(full_name, '') into who from profiles where id = new.created_by;
    select coalesce(name_ar, '') into wname from warehouses where id = new.warehouse_id;
    v_body := new.number || ' — ' || who || case when wname <> '' then ' — ' || wname else '' end;
    if new.request_type = 'maintenance' then
      perform notify_perm('mprice', new.created_by, 'rfq_new', 'طلب عرض سعر جديد للصيانة', 'New maintenance request for quotation', v_body, '#/rfq/' || new.id);
    else
      perform notify_roles(array['purchasing'], new.created_by, 'rfq_new', 'طلب عرض سعر جديد', 'New request for quotation', v_body, '#/rfq/' || new.id);
    end if;
  elsif new.status = 'closed' and old.status = 'open' and new.created_by is distinct from auth.uid() then
    select name into sup from suppliers where id = new.chosen_supplier_id;
    perform notify_users(array[new.created_by], 'rfq_done',
      'تم تسعير طلب عرض السعر', 'Quotation request completed',
      new.number || coalesce(' — ' || sup, ''), '#/rfq/' || new.id);
  end if;
  return new;
end $$;
revoke execute on function public.rfq_notify() from anon, public, authenticated;

-- الدوال التالية كما في rfq_link.sql، مع الصلاحية والإشعار حسب نوع الطلب
create or replace function public.rfq_link_make(p_rfq_supplier bigint)
returns text language plpgsql security definer set search_path = public as $$
declare v_token text; r record;
begin
  select q.status, q.needed_by into r from rfq_suppliers s join rfqs q on q.id = s.rfq_id
   where s.id = p_rfq_supplier and pr_perm(q.request_type, 'rfq') and (wh_ok(q.warehouse_id) or q.created_by = auth.uid());
  if not found then raise exception 'NOT_ALLOWED'; end if;
  if r.status <> 'open' then raise exception 'RFQ_CLOSED'; end if;
  if r.needed_by < (now() at time zone 'Asia/Kuwait')::date then raise exception 'RFQ_LINK_EXPIRED'; end if;
  insert into rfq_links (rfq_supplier_id, token, created_by)
  values (p_rfq_supplier, replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), auth.uid())
  on conflict (rfq_supplier_id) do nothing;
  select token into v_token from rfq_links where rfq_supplier_id = p_rfq_supplier;
  return v_token;
end $$;

create or replace function public.rfq_quote_submit(p_token text, p_prices jsonb, p_days integer default null, p_notes text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record; v_rfq bigint; v_note text := nullif(left(trim(p_notes), 500), ''); v_n int; v_who uuid[]; v_total numeric;
begin
  if p_token is null or length(p_token) <> 64 then raise exception 'RFQ_LINK_INVALID'; end if;
  if jsonb_typeof(p_prices) is distinct from 'object' then raise exception 'RFQ_BAD_PRICES'; end if;
  select s.rfq_id into v_rfq from rfq_links k join rfq_suppliers s on s.id = k.rfq_supplier_id where k.token = p_token;
  if not found then raise exception 'RFQ_LINK_INVALID'; end if;
  -- يمنع التعارض مع اختيار الفائز في اللحظة نفسها
  perform 1 from rfqs where id = v_rfq for share;
  select s.id, s.quoted_at, k.submits, k.created_by, q.id as rfq, q.number, q.status, q.needed_by, q.request_type, p.name into r
    from rfq_links k join rfq_suppliers s on s.id = k.rfq_supplier_id
    join rfqs q on q.id = s.rfq_id join suppliers p on p.id = s.supplier_id
   where k.token = p_token for update of k, s;
  if not found then raise exception 'RFQ_LINK_INVALID'; end if;
  if r.status <> 'open' then raise exception 'RFQ_CLOSED'; end if;
  if r.needed_by < (now() at time zone 'Asia/Kuwait')::date then raise exception 'RFQ_LINK_EXPIRED'; end if;
  if r.submits >= 50 then raise exception 'RFQ_TOO_MANY'; end if;
  if p_days < 0 or p_days > 365 then raise exception 'RFQ_BAD_PRICES'; end if;

  select count(*) into v_n from jsonb_object_keys(p_prices);
  if v_n = 0
     or exists (select 1 from jsonb_each(p_prices) e where jsonb_typeof(e.value) <> 'number')
     or exists (select 1 from jsonb_each_text(p_prices) e where round(e.value::numeric, 3) not between 0.001 and 9999999)
     or exists (select 1 from jsonb_object_keys(p_prices) k
                 where not exists (select 1 from rfq_lines l where l.rfq_id = r.rfq and l.id::text = k)) then
    raise exception 'RFQ_BAD_PRICES';
  end if;

  delete from rfq_quotes where rfq_supplier_id = r.id;
  insert into rfq_quotes (rfq_supplier_id, rfq_line_id, unit_price)
  select r.id, e.key::bigint, round(e.value::numeric, 3) from jsonb_each_text(p_prices) e;
  update rfq_suppliers set quoted_at = now(), sent_at = coalesce(sent_at, now()), delivery_days = p_days, quote_notes = v_note where id = r.id;
  update rfq_links set submits = submits + 1 where rfq_supplier_id = r.id;
  select sum(qq.unit_price * l.quantity) into v_total from rfq_quotes qq join rfq_lines l on l.id = qq.rfq_line_id where qq.rfq_supplier_id = r.id;

  -- تنبيه المشتريات ومن أرسل الرابط (مرة كل 10 دقائق على الأكثر لنفس المورد)
  if r.quoted_at is null or r.quoted_at < now() - interval '10 minutes' then
    select array_agg(id) into v_who from profiles where active and (id = r.created_by
       or case when r.request_type = 'maintenance' then role::text <> 'admin' and user_perm(id, 'mprice') else role::text = 'purchasing' end);
    if v_who is null then select array_agg(id) into v_who from profiles where active and role::text = 'admin'; end if;
    if v_who is not null then
      perform notify_users(v_who, 'rfq_quote',
        case when r.quoted_at is null then 'وصل عرض سعر جديد' else 'مورد عدّل عرض سعره' end,
        case when r.quoted_at is null then 'New supplier quotation' else 'A supplier changed the quotation' end,
        r.number || ' — ' || r.name, '#/rfq/' || r.rfq);
    end if;
  end if;
  return jsonb_build_object('state', 'sent', 'total', v_total);
end $$;

create or replace function public.rfq_award(p_rfq bigint, p_supplier bigint, p_total numeric, p_type text default null)
returns bigint language plpgsql security invoker set search_path = public as $$
declare r rfqs%rowtype; v_rs bigint; v_total numeric; v_pr bigint; v_lines int; v_max_rs bigint; v_max numeric; v_pos numeric; v_f numeric := 0;
begin
  select * into r from rfqs where id = p_rfq for update;
  if not found or not pr_perm(r.request_type, 'rfq') then raise exception 'NOT_ALLOWED'; end if;
  if r.pr_id is not null then raise exception 'RFQ_HAS_PR'; end if;
  select id into v_rs from rfq_suppliers where rfq_id = p_rfq and supplier_id = p_supplier;
  select count(*) into v_lines from rfq_lines where rfq_id = p_rfq;
  select sum(qq.unit_price * l.quantity) into v_total from rfq_quotes qq join rfq_lines l on l.id = qq.rfq_line_id where qq.rfq_supplier_id = v_rs;
  if v_total is null then raise exception 'NEED_PRICES'; end if;
  if abs(v_total - p_total) > 0.0005 then raise exception 'RFQ_CHANGED'; end if;

  -- أغلى عرض مكتمل (بشرط أن يكون العرض المختار مكتملاً أيضاً)
  if (select count(*) from rfq_quotes where rfq_supplier_id = v_rs) = v_lines then
    select s.id, sum(qq.unit_price * l.quantity) into v_max_rs, v_max
      from rfq_suppliers s join rfq_quotes qq on qq.rfq_supplier_id = s.id join rfq_lines l on l.id = qq.rfq_line_id
     where s.rfq_id = p_rfq group by s.id having count(*) = v_lines order by 2 desc, 1 limit 1;
    select sum(greatest(m.unit_price - w.unit_price, 0) * l.quantity) into v_pos
      from rfq_lines l join rfq_quotes w on w.rfq_line_id = l.id and w.rfq_supplier_id = v_rs
      join rfq_quotes m on m.rfq_line_id = l.id and m.rfq_supplier_id = v_max_rs where l.rfq_id = p_rfq;
    if v_max > v_total and v_pos > 0 then v_f := least(1, (v_max - v_total) / v_pos); end if;
  end if;

  insert into purchase_requests (warehouse_id, unit_id, request_type, needed_by, direct_unit, notes, supplier_id, requested_by)
  values (r.warehouse_id, r.unit_id, case when r.request_type = 'maintenance' then r.request_type else coalesce(nullif(p_type, ''), r.request_type) end, r.needed_by,
          coalesce((select kind::text = 'site' from warehouses where id = r.warehouse_id), false),
          concat_ws(' — ', r.notes, 'من طلب عرض السعر ' || r.number), p_supplier, auth.uid())
  returning id into v_pr;
  insert into purchase_request_lines (request_id, item_id, quantity, unit, unit_price, list_price)
  select v_pr, l.item_id, l.quantity, l.unit, w.unit_price,
         nullif(w.unit_price + trunc(greatest(m.unit_price - w.unit_price, 0) * v_f, 3), w.unit_price)
    from rfq_lines l left join rfq_quotes w on w.rfq_line_id = l.id and w.rfq_supplier_id = v_rs
    left join rfq_quotes m on m.rfq_line_id = l.id and m.rfq_supplier_id = v_max_rs
   where l.rfq_id = p_rfq order by l.id;
  update rfqs set status = 'closed', chosen_supplier_id = p_supplier, pr_id = v_pr, closed_at = coalesce(closed_at, now()) where id = p_rfq;
  return v_pr;
end $$;
