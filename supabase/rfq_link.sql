-- =====================================================================
--  طلب عرض سعر: رابط لكل مورد يكتب فيه أسعاره بنفسه، بدون حساب
--  • لكل مورد في كل طلب رابط سري خاص (244 بت عشوائية) محفوظ في جدول لا يقرؤه إلا من له صلاحية "rfq".
--  • الزائر (anon) لا يصل إلى أي جدول. له دالتان فقط: عرض أصناف طلبه، وإرسال أسعاره.
--    لا يرى أسعار غيره ولا أسماءهم ولا المخزن أو الملاحظات أو الأسعار السابقة.
--  • الرابط يتوقف عند إغلاق الطلب، أو بعد آخر موعد للرد، أو عند حذف المورد من الطلب.
--  • اختيار العرض يحوّله إلى طلب شراء في عملية واحدة، والفرق عن أغلى عرض يدخل في «كم وفّرنا».
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create table if not exists public.rfq_links (
  rfq_supplier_id  bigint primary key references public.rfq_suppliers(id) on delete cascade,
  token            text not null unique,
  created_by       uuid references public.profiles(id) on delete set null,
  created_at       timestamptz not null default now(),
  opened_at        timestamptz,
  submits          integer not null default 0
);
alter table public.rfq_links enable row level security;
revoke all on public.rfq_links from anon, authenticated, public;
grant select on public.rfq_links to authenticated;
drop policy if exists "rfq_links_read" on public.rfq_links;
create policy "rfq_links_read" on public.rfq_links for select to authenticated
  using (public.has_perm('rfq') and exists (select 1 from public.rfq_suppliers s join public.rfqs q on q.id = s.rfq_id where s.id = rfq_supplier_id));

-- رابط المورد: يُنشأ أول مرة، ثم يرجع نفسه
create or replace function public.rfq_link_make(p_rfq_supplier bigint)
returns text language plpgsql security definer set search_path = public as $$
declare v_token text; r record;
begin
  if not has_perm('rfq') then raise exception 'NOT_ALLOWED'; end if;
  select q.status, q.needed_by into r from rfq_suppliers s join rfqs q on q.id = s.rfq_id
   where s.id = p_rfq_supplier and (wh_ok(q.warehouse_id) or q.created_by = auth.uid());
  if not found then raise exception 'NOT_ALLOWED'; end if;
  if r.status <> 'open' then raise exception 'RFQ_CLOSED'; end if;
  if r.needed_by < (now() at time zone 'Asia/Kuwait')::date then raise exception 'RFQ_LINK_EXPIRED'; end if;
  insert into rfq_links (rfq_supplier_id, token, created_by)
  values (p_rfq_supplier, replace(gen_random_uuid()::text || gen_random_uuid()::text, '-', ''), auth.uid())
  on conflict (rfq_supplier_id) do nothing;
  select token into v_token from rfq_links where rfq_supplier_id = p_rfq_supplier;
  return v_token;
end $$;

-- المورد: عرض أصناف طلبه (بدون حساب)
create or replace function public.rfq_quote_open(p_token text)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r record;
begin
  if p_token is null or length(p_token) <> 64 then return jsonb_build_object('state', 'invalid'); end if;
  select s.id, s.rfq_id, s.delivery_days, s.quote_notes, s.quoted_at, q.number, q.status, q.needed_by, p.name into r
    from rfq_links k join rfq_suppliers s on s.id = k.rfq_supplier_id
    join rfqs q on q.id = s.rfq_id join suppliers p on p.id = s.supplier_id
   where k.token = p_token;
  if not found then return jsonb_build_object('state', 'invalid'); end if;
  if r.status <> 'open' then return jsonb_build_object('state', 'closed'); end if;
  if r.needed_by < (now() at time zone 'Asia/Kuwait')::date then return jsonb_build_object('state', 'expired'); end if;
  update rfq_links set opened_at = now() where token = p_token and opened_at is null;
  return jsonb_build_object(
    'state', 'open', 'number', r.number, 'supplier', r.name, 'reply_by', r.needed_by,
    'days', r.delivery_days, 'notes', r.quote_notes,
    'lines', (select jsonb_agg(jsonb_build_object('id', l.id, 'name_ar', i.name_ar, 'name_en', i.name_en, 'qty', l.quantity,
                                                  'unit', coalesce(l.unit, i.unit), 'price', qq.unit_price) order by l.id)
                from rfq_lines l join items i on i.id = l.item_id
                left join rfq_quotes qq on qq.rfq_line_id = l.id and qq.rfq_supplier_id = r.id
               where l.rfq_id = r.rfq_id));
end $$;

-- المورد: إرسال الأسعار أو تعديلها ما دام الرابط مفتوحاً. p_prices = {"رقم البند": السعر}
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
  select s.id, s.quoted_at, k.submits, k.created_by, q.id as rfq, q.number, q.status, q.needed_by, p.name into r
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
    select array_agg(id) into v_who from profiles where active and (role::text = 'purchasing' or id = r.created_by);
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

-- اختيار عرض مورد: يغلق الطلب وينشئ طلب الشراء بأسعاره في عملية واحدة، بصلاحيات المستخدم نفسه.
-- p_total: المجموع الذي رآه المستخدم؛ إذا عدّل المورد سعره في هذه الأثناء يُرفض الاختيار ليراجع السعر الجديد.
-- التوفير = أغلى عرض كامل − العرض المختار. يُوزَّع على «السعر قبل التفاوض» للبنود الأرخص بحيث لا يزيد مجموعه عن هذا الفرق.
create or replace function public.rfq_award(p_rfq bigint, p_supplier bigint, p_total numeric, p_type text default null)
returns bigint language plpgsql security invoker set search_path = public as $$
declare r rfqs%rowtype; v_rs bigint; v_total numeric; v_pr bigint; v_lines int; v_max_rs bigint; v_max numeric; v_pos numeric; v_f numeric := 0;
begin
  if not has_perm('rfq') then raise exception 'NOT_ALLOWED'; end if;
  select * into r from rfqs where id = p_rfq for update;
  if not found then raise exception 'NOT_ALLOWED'; end if;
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
  values (r.warehouse_id, r.unit_id, coalesce(nullif(p_type, ''), r.request_type), r.needed_by,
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

revoke execute on function public.rfq_link_make(bigint) from anon, public;
revoke execute on function public.rfq_award(bigint, bigint, numeric, text) from anon, public;
grant execute on function public.rfq_link_make(bigint) to authenticated;
grant execute on function public.rfq_award(bigint, bigint, numeric, text) to authenticated;
revoke execute on function public.rfq_quote_open(text) from public, authenticated;
revoke execute on function public.rfq_quote_submit(text, jsonb, integer, text) from public, authenticated;
grant execute on function public.rfq_quote_open(text) to anon;
grant execute on function public.rfq_quote_submit(text, jsonb, integer, text) to anon;
