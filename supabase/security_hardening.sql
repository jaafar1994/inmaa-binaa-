-- =====================================================================
--  سد ثغرات فحص الحماية (٢٦ ديسمبر ٢٠٢٦)
--  ١) الحساب الجديد يبدأ موقوفاً حتى يفعّله مدير النظام (إلا من اعتمده المدير مسبقاً)
--  ٢) صور التواقيع في جدول مستقل، وتظهر فقط مع المستند الذي يراه الموظف
--  ٣) اسم الموظف وجواله، ومن أنشأ المستند ومن اعتمده: لا يكتبها الموظف بنفسه
--  ٤) ملفات الفواتير والدفع لا تُحذف ولا تُستبدل، ولا يفتحها إلا من يرى مستندها
--  ٥) الموظف المحدد بقسائم لا يعمل خارجها
--  يمكن تشغيله أكثر من مرة. يُشغَّل بعد supplier_rating.sql
-- =====================================================================

-- ---------------------------------------------------------------------
--  ١) الحسابات الجديدة
-- ---------------------------------------------------------------------
create or replace function public.handle_new_user()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  a public.grg_approvals;
  v_first boolean := not exists (select 1 from public.profiles);
  v_on boolean;
begin
  select * into a from public.grg_approvals where email = lower(trim(new.email));
  -- اعتماد لم يُستخدم بعد: يدخل مباشرة. غير ذلك ينتظر التفعيل
  v_on := v_first or (a.email is not null and a.used_at is null);
  insert into public.profiles (id, email, full_name, role, perms, building_ids, whatsapp, active)
  values (
    new.id,
    new.email,
    coalesce(nullif(new.raw_user_meta_data->>'full_name', ''), a.full_name, split_part(new.email, '@', 1)),
    case when v_first then 'admin'::app_role
         when a.email is not null then a.role
         else 'viewer'::app_role end,
    coalesce(a.perms, '{}'::jsonb),
    coalesce(a.building_ids, '{}'::bigint[]),
    a.whatsapp,
    v_on
  );
  if a.email is not null then
    update public.grg_approvals set used_at = now() where email = a.email;
  end if;
  if not v_on then
    perform notify_roles(array['admin'], null, 'user_pending', 'حساب جديد ينتظر تفعيلك', 'A new account is waiting for activation',
      coalesce(nullif(left(new.raw_user_meta_data->>'full_name', 100), ''), '') || ' — ' || new.email, '#/users');
  end if;
  return new;
end $$;
revoke execute on function public.handle_new_user() from public, anon, authenticated;

-- ---------------------------------------------------------------------
--  ٢) التواقيع
-- ---------------------------------------------------------------------
create table if not exists public.profile_signatures (
  user_id uuid primary key references public.profiles(id) on delete cascade,
  signature text not null check (signature like 'data:image/png;base64,%' and length(signature) < 400000),
  updated_at timestamptz not null default now()
);
alter table public.profile_signatures enable row level security;
revoke all on public.profile_signatures from anon, authenticated;
grant select on public.profile_signatures to authenticated;
drop policy if exists sig_read on public.profile_signatures;
create policy sig_read on public.profile_signatures for select to authenticated
  using (public.my_role() is not null and (user_id = auth.uid() or public.my_role() = 'admin'));

-- أي توقيع يُكتب في profiles (من نسخة قديمة مفتوحة من الموقع) يُنقل إلى الجدول المستقل
create or replace function public.profile_signature_move()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.signature is not null then
    insert into profile_signatures (user_id, signature) values (new.id, new.signature)
    on conflict (user_id) do update set signature = excluded.signature, updated_at = now();
    new.signature := null;
  end if;
  return new;
end $$;
revoke execute on function public.profile_signature_move() from public, anon, authenticated;
drop trigger if exists trg_zz_signature_move on public.profiles;
create trigger trg_zz_signature_move before update of signature on public.profiles
  for each row execute function public.profile_signature_move();
update public.profiles set signature = signature where signature is not null;

create or replace function public.set_signature(p_user uuid, p_signature text)
returns void language plpgsql security definer set search_path = public as $$
declare uname text; lbl text;
begin
  if my_role() is null or p_user is null or (p_user <> auth.uid() and my_role() <> 'admin') then raise exception 'NOT_ALLOWED'; end if;
  if p_signature is null then
    delete from profile_signatures where user_id = p_user;
  else
    insert into profile_signatures (user_id, signature) values (p_user, p_signature)
    on conflict (user_id) do update set signature = excluded.signature, updated_at = now();
  end if;
  select coalesce(nullif(full_name, ''), email) into uname from profiles where id = auth.uid();
  select coalesce(nullif(full_name, ''), email) into lbl from profiles where id = p_user;
  insert into audit_log (user_id, user_name, action, table_name, record_id, label, changed, new_data)
  values (auth.uid(), uname, 'update', 'profiles', p_user::text, left(lbl, 200), array['signature'],
          jsonb_build_object('signature', case when p_signature is not null then '[signature]' end));
end $$;
revoke execute on function public.set_signature(uuid, text) from public, anon;
grant execute on function public.set_signature(uuid, text) to authenticated;

-- تواقيع مستند واحد: pr طلب شراء، po أمر شراء، ret مرتجع — لمن يرى المستند نفسه
create or replace function public.doc_signatures(p_kind text, p_id bigint)
returns table (user_id uuid, signature text)
language sql stable security definer set search_path = public as $$
  with o as (
    select x.id, x.request_id, x.created_by, x.approved_by, x.status from purchase_orders x
     where p_kind = 'po' and x.id = p_id and my_role() is not null and can_read_po() and wh_ok(x.warehouse_id)
  ), r as (
    select x.id from purchase_requests x
     where my_role() is not null and can_see_pr(x.requested_by, x.request_type)
       and (wh_ok(x.warehouse_id) or x.requested_by = auth.uid())
       and ((p_kind = 'pr' and x.id = p_id) or x.id in (select request_id from o))
  ), who as (
    select created_by as uid from o
    union select approved_by from o where status <> 'draft'
    union select e.user_id from purchase_request_events e where e.request_id in (select id from r)
    union select t.created_by from purchase_returns t
           where p_kind = 'ret' and t.id = p_id and my_role() is not null and can_read_po() and wh_ok(t.warehouse_id)
  )
  select s.user_id, s.signature from profile_signatures s where s.user_id in (select uid from who)
$$;
revoke execute on function public.doc_signatures(text, bigint) from public, anon;
grant execute on function public.doc_signatures(text, bigint) to authenticated;

-- ---------------------------------------------------------------------
--  ٣) بيانات لا يكتبها الموظف بنفسه
-- ---------------------------------------------------------------------
create or replace function public.guard_profile_self()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is not null and not has_role(array['admin'])
     and (new.full_name is distinct from old.full_name or new.whatsapp is distinct from old.whatsapp
          or new.grg_suspended is distinct from old.grg_suspended or new.created_at is distinct from old.created_at) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;
revoke execute on function public.guard_profile_self() from public, anon, authenticated;
drop trigger if exists trg_guard_profile_self on public.profiles;
create trigger trg_guard_profile_self before update on public.profiles
  for each row execute function public.guard_profile_self();

-- الدوال الداخلية (الاعتماد وإصدار الأمر) تكتب هذه الحقول، والموظف لا يكتبها مباشرة
create or replace function public.guard_po_people()
returns trigger language plpgsql set search_path = public as $$
begin
  if current_user <> 'authenticated' then return new; end if;
  if tg_op = 'INSERT' then
    new.created_by := auth.uid(); new.approved_by := null; new.request_id := null; new.number := null;
  elsif (new.created_by, new.approved_by, new.request_id, new.number)
        is distinct from (old.created_by, old.approved_by, old.request_id, old.number) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;
drop trigger if exists trg_a_guard_people on public.purchase_orders;
create trigger trg_a_guard_people before insert or update on public.purchase_orders
  for each row execute function public.guard_po_people();

create or replace function public.guard_pr_people()
returns trigger language plpgsql set search_path = public as $$
begin
  if current_user <> 'authenticated' then return new; end if;
  if tg_op = 'INSERT' then
    new.priced_by := null; new.priced_at := null; new.prop_by := null; new.prop_at := null; new.gm_by := null; new.gm_at := null;
    new.fin_by := null; new.fin_at := null; new.final_by := null; new.final_at := null; new.po_id := null; new.number := null;
  elsif (new.priced_by, new.priced_at, new.prop_at, new.gm_at, new.fin_at, new.final_at)
        is distinct from (old.priced_by, old.priced_at, old.prop_at, old.gm_at, old.fin_at, old.final_at) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;
drop trigger if exists trg_a_guard_people on public.purchase_requests;
create trigger trg_a_guard_people before insert or update on public.purchase_requests
  for each row execute function public.guard_pr_people();

-- ---------------------------------------------------------------------
--  ٤) الملفات (الموقع لا يحذف ولا يستبدل أي ملف، فالحذف لمدير النظام فقط)
-- ---------------------------------------------------------------------
-- المسار: po/رقم/.. ، po_pdf/رقم/.. ، pr/رقم/.. ، proof/po/رقم/.. ، proof/pr/رقم/.. ، proof/sup/رقم/.. ، warranty/رقم/.. ، rfq_pdf/رقم/..
create or replace function public.doc_file_ok(p_name text)
returns boolean language plpgsql stable security definer set search_path = public as $$
declare p text[] := string_to_array(p_name, '/'); k text := p[1]; n text := p[2]; v bigint;
begin
  if my_role() is null then return false; end if;
  if my_role() = 'admin' then return true; end if;
  if k = 'proof' then k := p[2]; n := p[3]; if k = 'sup' then return can_supplier_balance(); end if; end if;
  if n !~ '^\d{1,15}$' or n is null then return false; end if;
  v := n::bigint;
  if k in ('po', 'po_pdf') then
    return (can_read_po() and exists (select 1 from purchase_orders o where o.id = v and wh_ok(o.warehouse_id))) or pr_file_ok(p_name);
  elsif k = 'pr' then
    return (can_read_po() and exists (select 1 from purchase_requests r where r.id = v and wh_ok(r.warehouse_id))) or pr_file_ok(p_name);
  elsif k = 'warranty' then
    return exists (select 1 from unnest(array['view_buildings', 'warranty_add', 'warranty_edit', 'mpr', 'mprice', 'view_mrequests']) x where has_perm(x))
       and exists (select 1 from unit_warranties w join building_units u on u.id = w.unit_id where w.id = v and bld_ok(u.building_id));
  elsif k = 'rfq_pdf' then
    return exists (select 1 from rfqs q where q.id = v and (wh_ok(q.warehouse_id) or q.created_by = auth.uid())
                    and (pr_perm(q.request_type, 'rfq') or can_see_pr(q.created_by, q.request_type))
                    and (q.request_type is distinct from 'maintenance' or not mprice_hidden()));
  end if;
  return false;
end $$;
revoke execute on function public.doc_file_ok(text) from public, anon;
grant execute on function public.doc_file_ok(text) to authenticated;

drop policy if exists invoices_read on storage.objects;
create policy invoices_read on storage.objects for select to authenticated
  using (bucket_id = 'invoices' and public.doc_file_ok(name));
drop policy if exists invoices_update on storage.objects;
drop policy if exists invoices_delete on storage.objects;
create policy invoices_delete on storage.objects for delete to authenticated
  using (bucket_id = 'invoices' and public.my_role() = 'admin');

-- ---------------------------------------------------------------------
--  ٥) حدود القسائم
-- ---------------------------------------------------------------------
create or replace function public.can_edit_pr(p_id bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from purchase_requests r where r.id = p_id and (
           (r.status::text in ('draft', 'submitted') and r.requested_by = auth.uid())
        or (r.status::text in ('submitted', 'returned') and public.pr_perm(r.request_type, 'price') and public.wh_ok(r.warehouse_id))))
$$;

create or replace function public.rfq_can(p_rfq bigint)
returns boolean language sql stable security definer set search_path = public as $$
  select exists (select 1 from rfqs r where r.id = p_rfq and pr_perm(r.request_type, 'rfq') and (wh_ok(r.warehouse_id) or r.created_by = auth.uid()))
$$;

alter policy po_insert on public.purchase_orders
  with check (has_perm('po') and status = 'draft'::po_status and wh_ok(warehouse_id));
alter policy po_update on public.purchase_orders
  using (status = 'draft'::po_status and has_perm('po_edit') and wh_ok(warehouse_id))
  with check (status = 'draft'::po_status and wh_ok(warehouse_id));
alter policy po_delete on public.purchase_orders
  using (status = 'draft'::po_status and wh_ok(warehouse_id)
         and (has_perm('po_del') or (has_perm('po') and created_by = auth.uid() and po_is_empty(id))));
alter policy pr_delete on public.purchase_requests
  using ((status::text = 'submitted' and (requested_by = auth.uid() or (pr_perm(request_type, 'del_pr') and wh_ok(warehouse_id))))
         or (status::text = 'draft' and requested_by = auth.uid()));
alter policy rfq_update on public.rfqs
  using ((pr_perm(request_type, 'rfq') and (wh_ok(warehouse_id) or created_by = auth.uid())) or rfq_owner_can_edit(id));
alter policy rfq_delete on public.rfqs
  using (((pr_perm(request_type, 'rfq') or pr_perm(request_type, 'del_pr')) and (wh_ok(warehouse_id) or created_by = auth.uid())) or rfq_owner_can_edit(id));

alter policy write_update on public.buildings using (has_perm('buildings_edit') and bld_ok(id)) with check (has_perm('buildings_edit') and bld_ok(id));
alter policy write_delete on public.buildings using (has_perm('del_buildings') and bld_ok(id));
alter policy bu_insert on public.building_units with check (has_perm('units_add') and bld_ok(building_id));
alter policy bu_update on public.building_units using (has_perm('units_edit') and bld_ok(building_id)) with check (has_perm('units_edit') and bld_ok(building_id));
alter policy bu_delete on public.building_units using (has_perm('units_edit') and bld_ok(building_id));
alter policy ui_insert on public.unit_items with check (has_perm('units_add') and exists (select 1 from building_units u where u.id = unit_id));
alter policy ui_update on public.unit_items using (has_perm('units_edit') and exists (select 1 from building_units u where u.id = unit_id))
  with check (has_perm('units_edit') and exists (select 1 from building_units u where u.id = unit_id));
alter policy ui_delete on public.unit_items using (has_perm('units_edit') and exists (select 1 from building_units u where u.id = unit_id));
alter policy uw_insert on public.unit_warranties with check (has_perm('warranty_add') and exists (select 1 from building_units u where u.id = unit_id));
alter policy uw_update on public.unit_warranties
  using ((has_perm('warranty_edit') or (has_perm('warranty_add') and doc_path is null)) and exists (select 1 from building_units u where u.id = unit_id))
  with check ((has_perm('warranty_edit') or has_perm('warranty_add')) and exists (select 1 from building_units u where u.id = unit_id));
alter policy uw_delete on public.unit_warranties using (has_perm('warranty_edit') and exists (select 1 from building_units u where u.id = unit_id));
alter policy write_update on public.warehouses using (has_perm('warehouses_edit') and (kind <> 'site' or wh_ok(id)))
  with check (has_perm('warehouses_edit') and (kind <> 'site' or wh_ok(id)));
alter policy write_delete on public.warehouses using (has_perm('del_warehouses') and (kind <> 'site' or wh_ok(id)));

-- سطر الفحص يُضاف داخل الدوال الموجودة، ويتوقف كل شيء إذا كانت الدالة غير متوقعة
create or replace function pg_temp.fn_patch(p_fn text, p_mark text, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn::regprocedure);
begin
  if position(p_mark in d) > 0 then return; end if;
  if (length(d) - length(replace(d, p_old, ''))) / length(p_old) <> 1 then raise exception 'unexpected definition: %', p_fn; end if;
  execute replace(d, p_old, p_new);
end $$;

select pg_temp.fn_patch('public.pr_action(bigint,text,text)', 'wh_ok(pr.warehouse_id)',
  'if not found then raise exception ''PR not found''; end if;',
  'if not found then raise exception ''PR not found''; end if;
  if not (wh_ok(pr.warehouse_id) or pr.requested_by is not distinct from auth.uid()) then raise exception ''NOT_ALLOWED''; end if;');
select pg_temp.fn_patch('public.set_po_status(bigint,po_status)', 'wh_ok(po.warehouse_id)',
  'if not found then raise exception ''PO not found''; end if;',
  'if not found then raise exception ''PO not found''; end if;
  if not wh_ok(po.warehouse_id) then raise exception ''NOT_ALLOWED''; end if;');
select pg_temp.fn_patch('public.set_po_discount(bigint,numeric)', 'wh_ok(po.warehouse_id)',
  'if not found then raise exception ''NOT_FOUND''; end if;',
  'if not found then raise exception ''NOT_FOUND''; end if;
  if not wh_ok(po.warehouse_id) then raise exception ''NOT_ALLOWED''; end if;');
select pg_temp.fn_patch('public.create_purchase_return(bigint,date,text,jsonb)', 'wh_ok(po.warehouse_id)',
  'if not found then raise exception ''PO not found''; end if;',
  'if not found then raise exception ''PO not found''; end if;
  if not wh_ok(po.warehouse_id) then raise exception ''NOT_ALLOWED''; end if;');
-- النقل: من مخزن قسائمه أو من المخزن الرئيسي، وإليهما فقط
select pg_temp.fn_patch('public.transfer_stock(bigint,bigint,bigint,numeric,text)', 'w.kind = ''site''',
  'if p_from = p_to then',
  'if exists (select 1 from warehouses w where w.id in (p_from, p_to) and w.kind = ''site'' and not wh_ok(w.id)) then raise exception ''NOT_ALLOWED''; end if;
  if p_from = p_to then');
-- عمود «له توقيع» في النسخة الاحتياطية
select pg_temp.fn_patch('public.backup_sheets()', 'profile_signatures',
  'bk_yn(p.signature is not null)', 'bk_yn(exists (select 1 from profile_signatures sg where sg.user_id = p.id))');
