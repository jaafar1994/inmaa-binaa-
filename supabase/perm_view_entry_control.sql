-- =====================================================================
--  فصل الصلاحيات: رؤية / إدخال / تحكم
--  لكل قسم من البيانات الأساسية (القسائم، الأصناف، التصنيفات، المخازن، الموردون):
--    رؤية  = view_<القسم>      (كما هي)
--    إدخال = <القسم>           (إضافة سجل جديد فقط)
--    تحكم  = <القسم>_edit      (تعديل السجلات الموجودة، وحذف الوحدات والكفالات وأصناف الوحدة)
--  حذف القسيمة/الصنف/المورد/المخزن/التصنيف يبقى بصلاحية «الحذف» العامة كما هو.
--  الافتراضي لصلاحية التحكم = نفس صلاحية الإدخال للحساب (الدور أو التخصيص)،
--  لذلك لا يتغيّر شيء لأي مستخدم حالي حتى يغيّره المدير من 🔐 الصلاحيات.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================

-- الافتراضي حسب الدور: <القسم>_edit يتبع <القسم>
create or replace function public.role_perm_default(p_role text, p_key text)
returns boolean language sql immutable as $$
  select case
    when p_role = 'admin' then true
    when p_key like 'view\_%' then true
    when p_key like '%\_edit' then public.role_perm_default(p_role, left(p_key, -5))
    when p_key = 'see_all_pr' then p_role <> 'requester'
    when p_key = 'warehouses' then p_role in ('storekeeper')
    when p_key in ('buildings', 'items', 'categories') then p_role in ('storekeeper', 'purchasing')
    when p_key in ('suppliers', 'price', 'po', 'rfq', 'pr_store') then p_role in ('purchasing')
    when p_key = 'move' then p_role in ('storekeeper')
    when p_key = 'pr' then p_role in ('purchasing', 'storekeeper', 'requester')
    when p_key in ('gm', 'approve') then p_role in ('general_manager')
    when p_key = 'finance' then p_role in ('finance')
    when p_key = 'receive' then p_role in ('storekeeper')
    else false
  end
$$;

-- صلاحية الحساب: إذا لم تُخصَّص <القسم>_edit تتبع تخصيص <القسم> (إن وُجد) ثم الدور
create or replace function public.has_perm(p_key text)
returns boolean language sql stable security definer set search_path = public as $$
  select coalesce((
    select case when p.role::text = 'admin' then true
                else coalesce((p.perms ->> p_key)::boolean,
                              case when p_key like '%\_edit' then (p.perms ->> left(p_key, -5))::boolean end,
                              public.role_perm_default(p.role::text, p_key)) end
      from public.profiles p where p.id = auth.uid() and p.active), false)
$$;
revoke execute on function public.has_perm(text) from anon, public;
grant execute on function public.has_perm(text) to authenticated;

-- البيانات الأساسية: الإضافة بصلاحية الإدخال، والتعديل بصلاحية التحكم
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
    execute format('drop policy if exists "write_update" on public.%I', r.tbl);
    execute format($p$create policy "write_update" on public.%I for update to authenticated
                     using (public.has_perm(%L))
                     with check (public.has_perm(%L))$p$, r.tbl, r.perm || '_edit', r.perm || '_edit');
  end loop;
end $$;

-- وحدات القسيمة وأصناف الوحدة: الإضافة إدخال، والتعديل والحذف تحكم
drop policy if exists "bu_update" on public.building_units;
create policy "bu_update" on public.building_units for update to authenticated
  using (public.has_perm('buildings_edit'))
  with check (public.has_perm('buildings_edit'));
drop policy if exists "bu_delete" on public.building_units;
create policy "bu_delete" on public.building_units for delete to authenticated
  using (public.has_perm('buildings_edit'));

drop policy if exists "ui_update" on public.unit_items;
create policy "ui_update" on public.unit_items for update to authenticated
  using (public.has_perm('buildings_edit'))
  with check (public.has_perm('buildings_edit'));
drop policy if exists "ui_delete" on public.unit_items;
create policy "ui_delete" on public.unit_items for delete to authenticated
  using (public.has_perm('buildings_edit'));

-- الكفالات: التعديل والحذف تحكم. صاحب الإدخال يستطيع فقط رفع صورة لكفالة ليس لها صورة بعد
drop policy if exists "uw_update" on public.unit_warranties;
create policy "uw_update" on public.unit_warranties for update to authenticated
  using (public.has_perm('buildings_edit') or (public.has_perm('buildings') and doc_path is null))
  with check (public.has_perm('buildings_edit') or public.has_perm('buildings'));
drop policy if exists "uw_delete" on public.unit_warranties;
create policy "uw_delete" on public.unit_warranties for delete to authenticated
  using (public.has_perm('buildings_edit'));

create or replace function public.uw_entry_only_doc()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if auth.uid() is null or has_perm('buildings_edit') then return new; end if;
  if (new.unit_id, new.item_id, new.supplier_id, new.start_date, new.end_date, new.notes)
     is distinct from (old.unit_id, old.item_id, old.supplier_id, old.start_date, old.end_date, old.notes) then
    raise exception 'NOT_ALLOWED';
  end if;
  return new;
end $$;
drop trigger if exists trg_uw_entry_only_doc on public.unit_warranties;
create trigger trg_uw_entry_only_doc before update on public.unit_warranties
  for each row execute function public.uw_entry_only_doc();

-- أصناف المورد: الإضافة إدخال، والتعديل والحذف تحكم (أو أوامر الشراء / التسعير كما كانت)
drop policy if exists "si_write" on public.supplier_items;
drop policy if exists "si_insert" on public.supplier_items;
create policy "si_insert" on public.supplier_items for insert to authenticated
  with check (public.has_perm('suppliers') or public.has_perm('po') or public.has_perm('price'));
drop policy if exists "si_update" on public.supplier_items;
create policy "si_update" on public.supplier_items for update to authenticated
  using (public.has_perm('suppliers_edit') or public.has_perm('po') or public.has_perm('price'))
  with check (public.has_perm('suppliers_edit') or public.has_perm('po') or public.has_perm('price'));
drop policy if exists "si_delete" on public.supplier_items;
create policy "si_delete" on public.supplier_items for delete to authenticated
  using (public.has_perm('suppliers_edit') or public.has_perm('po') or public.has_perm('price'));
