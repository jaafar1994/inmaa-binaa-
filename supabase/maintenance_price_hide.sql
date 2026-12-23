-- =====================================================================
--  صلاحية «السعر والمورد في طلبات الصيانة» (view_mprices)
--  • الافتراضي: مسموح للجميع كما كان. إذا أوقفها المدير عن حساب، لا يصله السعر ولا المورد:
--    في طلب الصيانة وبنوده، وعروض أسعاره، وملفات فواتيره، وإشعاراته، وسجل الأسعار، ومصروف القسيمة.
--  • الطلب المُسعّر لا يُقرأ من الجدول لهذا الحساب، بل من maint_requests_masked بعد حذف هذه الخانات.
--  • من يسعّر أو يوافق على طلبات الصيانة يرى السعر دائماً، لأن عمله يحتاجه.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد plot_scope_requests.sql
-- =====================================================================
create or replace function public.user_mprice_hidden(p_uid uuid)
returns boolean language sql stable security definer set search_path = public as $$
  select not (user_perm(p_uid, 'view_mprices') or user_perm(p_uid, 'mprice') or user_perm(p_uid, 'mprop')
              or user_perm(p_uid, 'mgm') or user_perm(p_uid, 'mfinance'))
$$;
revoke execute on function public.user_mprice_hidden(uuid) from public, anon, authenticated;
create or replace function public.mprice_hidden()
returns boolean language sql stable security definer set search_path = public as $$
  select user_mprice_hidden(auth.uid())
$$;
revoke execute on function public.mprice_hidden() from public, anon;
grant execute on function public.mprice_hidden() to authenticated;

-- هل في بنود الطلب سعر أو مورد؟
create or replace function public.pr_lines_priced(p_id bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from purchase_request_lines where request_id = p_id
                  and (unit_price is not null or list_price is not null or supplier_id is not null))
$$;
revoke execute on function public.pr_lines_priced(bigint) from public, anon;
grant execute on function public.pr_lines_priced(bigint) to authenticated;

-- ---------- طلب الصيانة ----------
-- البنود والسجل يتبعان سياسة الطلب (exists)
drop policy if exists "pr_read" on public.purchase_requests;
create policy "pr_read" on public.purchase_requests for select to authenticated
  using (public.can_see_pr(requested_by, request_type) and (public.wh_ok(warehouse_id) or requested_by = auth.uid())
         and (status::text <> 'draft' or requested_by = auth.uid())
         and (request_type is distinct from 'maintenance' or not (select public.mprice_hidden())
              or (supplier_id is null and priced_at is null and invoice_no is null and not public.pr_lines_priced(id))));

-- نفس الطلبات التي يحق للحساب رؤيتها، بدون السعر والمورد والفاتورة والدفع
create or replace function public.maint_requests_masked(p_id bigint default null)
returns jsonb language sql stable security definer set search_path = public as $$
  select coalesce(jsonb_agg(x.j order by x.created_at desc), '[]'::jsonb) from (
    select r.created_at,
      (to_jsonb(r) - array['supplier_id', 'discount', 'invoice_no', 'invoice_path', 'invoice_name', 'invoice_files', 'payment_method',
                           'cheque_no', 'paid', 'paid_at', 'due_date', 'proof_path', 'proof_name', 'proof_files', 'last_comment'])
      || jsonb_build_object(
        'last_comment', case when r.status::text in ('returned', 'rejected') then r.last_comment end,
        'suppliers', null,
        'warehouses', (select jsonb_build_object('code', w.code, 'name_ar', w.name_ar, 'name_en', w.name_en, 'kind', w.kind) from warehouses w where w.id = r.warehouse_id),
        'requester', (select jsonb_build_object('full_name', p.full_name) from profiles p where p.id = r.requested_by),
        'purchase_request_lines', coalesce((select jsonb_agg((to_jsonb(l) - array['unit_price', 'list_price', 'supplier_id'])
              || jsonb_build_object('items', jsonb_build_object('sku', i.sku, 'name_ar', i.name_ar, 'name_en', i.name_en, 'unit', i.unit)) order by l.id)
            from purchase_request_lines l join items i on i.id = l.item_id where l.request_id = r.id), '[]'::jsonb),
        'purchase_request_events', coalesce((select jsonb_agg((to_jsonb(e) - 'comment')
              -- تعليق التسعير والموافقات قد يذكر السعر أو المورد
              || jsonb_build_object('comment', case when e.action like '%\_return' or e.action like '%\_reject' or e.action in ('cancel', 'remind') then e.comment end,
                   'profiles', (select jsonb_build_object('full_name', p.full_name, 'role', p.role) from profiles p where p.id = e.user_id)) order by e.id)
            from purchase_request_events e where e.request_id = r.id), '[]'::jsonb)) as j
      from purchase_requests r
     where r.request_type = 'maintenance' and (p_id is null or r.id = p_id)
       and can_see_pr(r.requested_by, r.request_type) and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())
       and (r.status::text <> 'draft' or r.requested_by = auth.uid())) x
$$;
revoke execute on function public.maint_requests_masked(bigint) from public, anon;
grant execute on function public.maint_requests_masked(bigint) to authenticated;

-- ---------- عروض الأسعار ----------
-- بعد اختيار المورد يتابع الحساب طلب الصيانة نفسه بدل طلب العرض
drop policy if exists "rfq_read" on public.rfqs;
create policy "rfq_read" on public.rfqs for select to authenticated
  using ((public.pr_perm(request_type, 'rfq') or public.can_see_pr(created_by, request_type)) and (public.wh_ok(warehouse_id) or created_by = auth.uid())
         and (request_type is distinct from 'maintenance' or chosen_supplier_id is null or not (select public.mprice_hidden())));
drop policy if exists "rfq_read" on public.rfq_suppliers;
create policy "rfq_read" on public.rfq_suppliers for select to authenticated
  using (exists (select 1 from public.rfqs r where r.id = rfq_id and (public.pr_perm(r.request_type, 'rfq') or public.can_see_pr(r.created_by, r.request_type))
                    and (r.request_type is distinct from 'maintenance' or not (select public.mprice_hidden()))));
drop policy if exists "rfq_read" on public.rfq_quotes;
create policy "rfq_read" on public.rfq_quotes for select to authenticated
  using (exists (select 1 from public.rfq_suppliers s join public.rfqs r on r.id = s.rfq_id
                  where s.id = rfq_supplier_id and (public.pr_perm(r.request_type, 'rfq') or public.can_see_pr(r.created_by, r.request_type))
                    and (r.request_type is distinct from 'maintenance' or not (select public.mprice_hidden()))));

-- ---------- ملفات الفاتورة وإثبات الدفع ----------
create or replace function public.pr_file_ok(p_name text)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (
    select 1 from purchase_requests r
     where (r.invoice_path = p_name or r.proof_path = p_name
            or r.invoice_files @> jsonb_build_array(jsonb_build_object('path', p_name))
            or r.proof_files @> jsonb_build_array(jsonb_build_object('path', p_name)))
       and can_see_pr(r.requested_by, r.request_type)
       and (wh_ok(r.warehouse_id) or r.requested_by = auth.uid())
       and (r.status::text <> 'draft' or r.requested_by = auth.uid())
       and (r.request_type is distinct from 'maintenance' or not mprice_hidden()))
$$;

-- ---------- أماكن أخرى يُعرف منها السعر أو المورد ----------
do $$
declare d text;
begin
  d := pg_get_functiondef('public.item_price_stats()'::regprocedure);
  if position('mprice_hidden' in d) = 0 then
    if position('where my_role() is not null and wh_ok' in d) = 0 then raise exception 'item_price_stats: unexpected definition'; end if;
    execute replace(d, 'where my_role() is not null and wh_ok', 'where my_role() is not null and not mprice_hidden() and wh_ok');
  end if;
  d := pg_get_functiondef('public.plot_spending()'::regprocedure);
  if position('mprice_hidden' in d) = 0 then
    if position('and wh_ok(o.warehouse_id)' in d) = 0 then raise exception 'plot_spending: unexpected definition'; end if;
    execute replace(d, 'and wh_ok(o.warehouse_id)', 'and not mprice_hidden() and wh_ok(o.warehouse_id)');
  end if;
  -- دالة ربط GRG معرّفة في costing_link.sql، وليست في schema.sql
  d := coalesce(pg_get_functiondef(to_regprocedure('public.costing_pr_mine(text,text,text)')), 'mprice_hidden');
  if position('mprice_hidden' in d) = 0 then
    if position('''total'', (select' in d) = 0 then raise exception 'costing_pr_mine: unexpected definition'; end if;
    execute replace(replace(d, '''total'', (select', '''total'', case when r.request_type is distinct from ''maintenance'' or not mprice_hidden() then (select'),
                    'where l.request_id = r.id),
      ''lines''', 'where l.request_id = r.id) end,
      ''lines''');
  end if;
end $$;
-- آخر سعر لكل مورد
drop policy if exists "si_read" on public.supplier_items;
create policy "si_read" on public.supplier_items for select to authenticated
  using (public.my_role() is not null and not (select public.mprice_hidden()));
-- الحركات تحمل سعر الشراء
drop policy if exists "read_all" on public.stock_movements;
create policy "read_all" on public.stock_movements for select to authenticated
  using (public.my_role() is not null and public.wh_ok(warehouse_id) and not (select public.mprice_hidden()));

-- ---------- الإشعارات: رقم الطلب فقط، ويفتح طلب الصيانة ----------
create or replace function public.notification_price_mask()
returns trigger language plpgsql security definer set search_path = public as $$
declare doc bigint; r record;
begin
  doc := nullif(substring(new.link from '^#/(?:mrequests|orders|rfq)/(\d+)'), '')::bigint;
  if doc is null or not user_mprice_hidden(new.user_id) then return new; end if;
  if new.link like '#/orders/%' then
    select p.id, p.number into r from purchase_orders o join purchase_requests p on p.id = o.request_id
     where o.id = doc and p.request_type = 'maintenance';
    if found then new.body := r.number; new.link := '#/mrequests/' || r.id; end if;
  elsif new.link like '#/rfq/%' then
    select q.number, q.pr_id into r from rfqs q where q.id = doc and q.request_type = 'maintenance' and q.chosen_supplier_id is not null;
    if found then new.body := r.number; new.link := '#/mrequests' || coalesce('/' || r.pr_id, ''); end if;
  elsif new.body like '%د.ك%' then
    new.body := split_part(new.body, ' — ', 1);
  end if;
  return new;
end $$;
revoke execute on function public.notification_price_mask() from public, anon, authenticated;
-- بعد trg_notification_scope (الترتيب أبجدي)
drop trigger if exists trg_notification_zprice on public.notifications;
create trigger trg_notification_zprice before insert on public.notifications
  for each row execute function public.notification_price_mask();
