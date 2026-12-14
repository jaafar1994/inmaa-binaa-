-- =====================================================================
--  سجل النشاط (Audit log): كل إضافة أو تعديل أو حذف يقوم به أي مستخدم
--  يُسجَّل تلقائياً داخل قاعدة البيانات، ولا يراه إلا مدير النظام.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create table if not exists public.audit_log (
  id          bigint generated always as identity primary key,
  created_at  timestamptz not null default now(),
  user_id     uuid references auth.users(id) on delete set null,
  user_name   text,            -- اسم المستخدم وقت الحركة (يبقى حتى لو تغيّر الاسم لاحقاً)
  action      text not null check (action in ('insert', 'update', 'delete')),
  table_name  text not null,
  record_id   text,
  label       text,            -- وصف مختصر للسجل: رقم الطلب، اسم الصنف...
  changed     text[],          -- الحقول التي تغيّرت (للتعديل فقط)
  old_data    jsonb,
  new_data    jsonb
);
create index if not exists audit_log_created_idx on public.audit_log (created_at desc);
create index if not exists audit_log_user_idx on public.audit_log (user_id, created_at desc);
create index if not exists audit_log_table_idx on public.audit_log (table_name, created_at desc);

alter table public.audit_log enable row level security;
drop policy if exists audit_log_admin_read on public.audit_log;
create policy audit_log_admin_read on public.audit_log for select to authenticated using (public.my_role() = 'admin');
-- لا أحد يضيف أو يعدّل أو يحذف من السجل يدوياً؛ الإضافة فقط عبر الـ trigger
revoke all on public.audit_log from anon, authenticated;
grant select on public.audit_log to authenticated;

create or replace function public.audit_row()
returns trigger language plpgsql security definer set search_path = public as $$
declare
  o jsonb := case when tg_op in ('UPDATE', 'DELETE') then to_jsonb(old) end;
  n jsonb := case when tg_op in ('INSERT', 'UPDATE') then to_jsonb(new) end;
  r jsonb;
  ch text[];
  lbl text;
  par text;
  uname text;
begin
  -- لا نحفظ صورة التوقيع نفسها (كبيرة) بل نذكر أنها تغيّرت فقط
  if o ? 'signature' then o := o || jsonb_build_object('signature', case when o->>'signature' is null then null else '[signature]' end); end if;
  if n ? 'signature' then n := n || jsonb_build_object('signature', case when n->>'signature' is null then null else '[signature]' end); end if;

  if tg_op = 'UPDATE' then
    select array_agg(k order by k) into ch
      from jsonb_object_keys(n) k
     where k not in ('last_seen_at', 'updated_at') and (n->k) is distinct from (o->k);
    if ch is null and to_jsonb(new) -> 'signature' is not distinct from to_jsonb(old) -> 'signature' then
      return null; -- لا تغيير حقيقي (مثل تحديث "آخر ظهور")
    end if;
    if ch is null then ch := array['signature']; end if;
  end if;

  r := coalesce(n, o);

  -- رقم المستند الأب للبنود
  par := case
    when r ? 'request_id' and tg_table_name = 'purchase_request_lines' then (select number from purchase_requests where id::text = r->>'request_id')
    when r ? 'order_id' then (select number from purchase_orders where id::text = r->>'order_id')
    when r ? 'rfq_id' and tg_table_name in ('rfq_lines', 'rfq_suppliers') then (select number from rfqs where id::text = r->>'rfq_id')
    when tg_table_name = 'rfq_quotes' then (select q.number from rfq_suppliers s join rfqs q on q.id = s.rfq_id where s.id::text = r->>'rfq_supplier_id')
    when tg_table_name = 'building_units' then (select coalesce(code, name_ar) from buildings where id::text = r->>'building_id')
  end;

  lbl := coalesce(
    r->>'number',
    case when r ? 'item_id' then (select coalesce(sku || ' ', '') || name_ar from items where id::text = r->>'item_id') end,
    case when r ? 'supplier_id' and tg_table_name in ('rfq_suppliers', 'supplier_items') then (select name from suppliers where id::text = r->>'supplier_id') end,
    case when r ? 'sku' then (r->>'sku') || ' ' || coalesce(r->>'name_ar', '') end,
    case when r ? 'code' then (r->>'code') || ' ' || coalesce(r->>'name_ar', '') end,
    r->>'name_ar', r->>'name', r->>'full_name', r->>'email', r->>'domain', r->>'unit_no');
  if par is not null and lbl is distinct from par then lbl := par || coalesce(' · ' || lbl, ''); end if;

  select coalesce(nullif(full_name, ''), email) into uname from profiles where id = auth.uid();

  insert into audit_log (user_id, user_name, action, table_name, record_id, label, changed, old_data, new_data)
  values (auth.uid(), uname, lower(tg_op), tg_table_name, coalesce(r->>'id', r->>'domain'), left(lbl, 200), ch, o, n);
  return null;
end $$;
revoke execute on function public.audit_row() from authenticated, anon, public;

-- الجداول المراقبة (المخزون المحسوب والإشعارات غير مشمولة لأنها تتغيّر تلقائياً)
do $$
declare t text;
begin
  foreach t in array array[
    'profiles', 'allowed_domains', 'warehouses', 'categories', 'items', 'suppliers', 'supplier_items',
    'buildings', 'building_units', 'unit_warranties', 'stock_movements',
    'purchase_requests', 'purchase_request_lines', 'purchase_orders', 'purchase_order_lines',
    'rfqs', 'rfq_lines', 'rfq_suppliers', 'rfq_quotes']
  loop
    if to_regclass('public.' || t) is not null then
      execute format('drop trigger if exists trg_audit on public.%I', t);
      execute format('create trigger trg_audit after insert or update or delete on public.%I for each row execute function public.audit_row()', t);
    end if;
  end loop;
end $$;
