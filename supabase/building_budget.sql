-- =====================================================================
--  ميزانية القسيمة (اختيارية) وتنبيه قبل تجاوزها
--  • مدير النظام وحده يحدد المبلغ أو يغيّره أو يزيله.
--  • المصروف = صافي أوامر الشراء (بعد الخصم، بدون المسودة والملغاة) كما في صفحة القسيمة.
--  • تنبيه عند وصول المصروف إلى 80٪ من الميزانية، وعند تجاوزها،
--    وعند تسعير طلب شراء سيجعل المصروف يتجاوز الميزانية (قبل الشراء).
--  • التنبيه لا يمنع أي عملية: أي خطأ فيه لا يوقف حفظ الأمر أو الطلب.
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة.
-- =====================================================================
create table if not exists public.building_budgets (
  building_id  bigint primary key references public.buildings(id) on delete cascade,
  amount       numeric(14,3) not null check (amount > 0),
  alert_level  int not null default 0,          -- آخر تنبيه أُرسل: 0 لا شيء، 80 اقتراب، 100 تجاوز
  updated_by   uuid references public.profiles(id) on delete set null,
  updated_at   timestamptz not null default now()
);
alter table public.building_budgets enable row level security;
drop policy if exists "budget_read" on public.building_budgets;
create policy "budget_read" on public.building_budgets for select to authenticated
  using (public.my_role() is not null and public.has_perm('view_orders') and public.bld_ok(building_id));
-- الكتابة عبر الدالة set_building_budget فقط
revoke all on public.building_budgets from anon, authenticated;
grant select on public.building_budgets to authenticated;

-- مصروف القسيمة (مخزن القسيمة)
create or replace function public.building_spent(p_wh bigint)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(coalesce((select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = o.id), 0) - o.discount), 0)
    from purchase_orders o
   where o.warehouse_id = p_wh and o.status not in ('draft', 'cancelled')
$$;

create or replace function public.budget_money(p numeric)
returns text language sql immutable set search_path = public as $$
  select to_char(coalesce(p, 0), 'FM999,999,999,990.000') || ' د.ك'
$$;

-- من يصله التنبيه: أصحاب الأدوار المحددة، بشرط أن يحق لهم رؤية أوامر الشراء وهذه القسيمة
create or replace function public.budget_targets(p_wh bigint, p_roles text[], p_exclude uuid)
returns uuid[] language sql stable security definer set search_path = public as $$
  select array_agg(id) from profiles
   where active and role::text = any(p_roles) and id is distinct from p_exclude
     and user_perm(id, 'view_orders') and user_wh_ok(id, p_wh)
$$;

-- مقارنة المصروف بالميزانية وإرسال التنبيه مرة واحدة لكل مستوى
create or replace function public.budget_check(p_wh bigint, p_exclude uuid default null)
returns void language plpgsql security definer set search_path = public as $$
declare b record; spent numeric; lvl int; targets uuid[];
begin
  select g.building_id, g.amount, g.alert_level, x.code, x.name_ar into b
    from building_budgets g join buildings x on x.id = g.building_id
   where x.warehouse_id = p_wh for update of g;
  if not found then return; end if;
  spent := building_spent(p_wh);
  lvl := case when spent > b.amount then 100 when spent >= b.amount * 0.8 then 80 else 0 end;
  if lvl = b.alert_level then return; end if;
  update building_budgets set alert_level = lvl where building_id = b.building_id;
  if lvl < b.alert_level then return; end if;
  targets := budget_targets(p_wh, array['admin', 'general_manager', 'purchasing', 'maint_purchasing'], p_exclude);
  if targets is null then return; end if;
  if lvl = 100 then
    perform notify_users(targets, 'budget_over', 'تجاوزت القسيمة ميزانيتها', 'Plot is over its budget',
      b.code || ' — ' || b.name_ar || ' — المصروف ' || budget_money(spent) || ' من ' || budget_money(b.amount)
        || ' — الزيادة ' || budget_money(spent - b.amount), '#/buildings/' || b.building_id);
  else
    perform notify_users(targets, 'budget_near', 'اقتربت القسيمة من حد ميزانيتها', 'Plot is close to its budget',
      b.code || ' — ' || b.name_ar || ' — المصروف ' || budget_money(spent) || ' من ' || budget_money(b.amount)
        || ' (' || floor(spent * 100 / b.amount) || '٪) — المتبقي ' || budget_money(b.amount - spent), '#/buildings/' || b.building_id);
  end if;
end $$;

-- أي تغيير في أوامر الشراء: الفحص في نهاية العملية، بعد حفظ البنود والخصم
create or replace function public.budget_po_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare wh bigint;
begin
  begin
    if tg_table_name = 'purchase_order_lines' then
      select warehouse_id into wh from purchase_orders
       where id = case when tg_op = 'DELETE' then old.order_id else new.order_id end;
      if wh is not null then perform budget_check(wh); end if;
    else
      if tg_op <> 'INSERT' then perform budget_check(old.warehouse_id); end if;
      if tg_op = 'INSERT' or (tg_op = 'UPDATE' and new.warehouse_id is distinct from old.warehouse_id) then
        perform budget_check(new.warehouse_id);
      end if;
    end if;
  exception when others then
    raise warning 'budget_po_check: %', sqlerrm;   -- التنبيه لا يمنع الشراء
  end;
  return null;
end $$;
drop trigger if exists trg_budget_po on public.purchase_orders;
create constraint trigger trg_budget_po after insert or delete or update of status, discount, warehouse_id on public.purchase_orders
  deferrable initially deferred for each row execute function public.budget_po_check();
drop trigger if exists trg_budget_pol on public.purchase_order_lines;
create constraint trigger trg_budget_pol after insert or delete or update of quantity, unit_price on public.purchase_order_lines
  deferrable initially deferred for each row execute function public.budget_po_check();

-- عند تسعير طلب شراء: تنبيه المدير العام ومدير النظام إن كان سيتجاوز الميزانية
create or replace function public.budget_pr_check()
returns trigger language plpgsql security definer set search_path = public as $$
declare pr record; b record; net numeric; spent numeric; targets uuid[];
begin
  begin
    select id, number, warehouse_id, request_type, discount into pr from purchase_requests where id = new.request_id;
    select g.amount, x.code, x.name_ar into b
      from building_budgets g join buildings x on x.id = g.building_id where x.warehouse_id = pr.warehouse_id;
    if not found then return null; end if;
    select coalesce(sum(quantity * coalesce(unit_price, 0)), 0) - coalesce(pr.discount, 0) into net
      from purchase_request_lines where request_id = pr.id;
    spent := building_spent(pr.warehouse_id);
    if spent + net <= b.amount then return null; end if;
    targets := budget_targets(pr.warehouse_id, array['admin', 'general_manager'], new.user_id);
    if targets is null then return null; end if;
    perform notify_users(targets, 'budget_pr', 'طلب شراء سيتجاوز ميزانية القسيمة', 'Purchase request would exceed the plot budget',
      pr.number || ' — ' || b.code || ' — ' || b.name_ar || ' — قيمة الطلب ' || budget_money(net)
        || case when spent > b.amount then ' — الميزانية متجاوزة بـ ' || budget_money(spent - b.amount)
                else ' — المتبقي من الميزانية ' || budget_money(b.amount - spent) end,
      case when pr.request_type is not distinct from 'maintenance' then '#/mrequests/' else '#/requests/' end || pr.id);
  exception when others then
    raise warning 'budget_pr_check: %', sqlerrm;
  end;
  return null;
end $$;
drop trigger if exists trg_budget_pr on public.purchase_request_events;
create trigger trg_budget_pr after insert on public.purchase_request_events
  for each row when (new.action = 'price') execute function public.budget_pr_check();

-- تحديد الميزانية أو تغييرها أو إزالتها (مبلغ فارغ = بدون ميزانية): مدير النظام فقط
create or replace function public.set_building_budget(p_building bigint, p_amount numeric)
returns void language plpgsql security definer set search_path = public as $$
declare b record; old_amount numeric; v numeric := round(p_amount, 3); uname text;
begin
  if my_role() is distinct from 'admin' then raise exception 'NOT_ALLOWED'; end if;
  select id, code, name_ar, warehouse_id into b from buildings where id = p_building;
  if not found then raise exception 'NOT_ALLOWED'; end if;
  if v is not null and v <= 0 then raise exception 'AMOUNT_POSITIVE'; end if;
  select amount into old_amount from building_budgets where building_id = p_building for update;
  if v is not distinct from old_amount then return; end if;
  if v is null then
    delete from building_budgets where building_id = p_building;
  else
    insert into building_budgets (building_id, amount, updated_by) values (p_building, v, auth.uid())
    on conflict (building_id) do update
      set amount = excluded.amount, alert_level = 0, updated_by = excluded.updated_by, updated_at = now();
    -- إن كان المصروف الحالي قريباً من المبلغ الجديد أو أعلى منه يُنبَّه الباقون فوراً
    perform budget_check(b.warehouse_id, auth.uid());
  end if;
  select coalesce(nullif(full_name, ''), email) into uname from profiles where id = auth.uid();
  insert into audit_log (user_id, user_name, action, table_name, record_id, label, changed, old_data, new_data)
  values (auth.uid(), uname,
          case when old_amount is null then 'insert' when v is null then 'delete' else 'update' end,
          'building_budgets', p_building::text, left(b.code || ' ' || b.name_ar, 200),
          case when old_amount is not null and v is not null then array['budget'] end,
          case when old_amount is not null then jsonb_build_object('budget', old_amount) end,
          case when v is not null then jsonb_build_object('budget', v) end);
end $$;

revoke execute on function public.building_spent(bigint) from public, anon, authenticated;
revoke execute on function public.budget_money(numeric) from public, anon, authenticated;
revoke execute on function public.budget_targets(bigint, text[], uuid) from public, anon, authenticated;
revoke execute on function public.budget_check(bigint, uuid) from public, anon, authenticated;
revoke execute on function public.budget_po_check() from public, anon, authenticated;
revoke execute on function public.budget_pr_check() from public, anon, authenticated;
revoke execute on function public.set_building_budget(bigint, numeric) from public, anon;
grant execute on function public.set_building_budget(bigint, numeric) to authenticated;
