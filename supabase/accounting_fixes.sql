-- =====================================================================
--  إصلاح الحسابات (٢٦ ديسمبر ٢٠٢٦)
--  ١) paid_amount: المبلغ المدفوع فعلاً لأمر الشراء، ولا يتغير إذا عُدّل الأمر أو أُلغي أو أُرجع منه بعد الدفع
--  ٢) المرتجع يحمل حصته من خصم المورد، فلا ترجع قيمة أكبر مما دُفع
--  ٣) مصروف القسيمة والميزانية بعد طرح المرتجع
--  ٤) تكلفة الصنف = متوسط سعر الشراء بعد الخصم، وكل حركة تحفظ تكلفتها وقت حدوثها
--  لا يحذف أي بيانات، ويمكن تشغيله أكثر من مرة. يُشغَّل بعد supplier_rating.sql
-- =====================================================================
create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

-- ---------------------------------------------------------------------
--  المرتجع وخصم المورد
-- ---------------------------------------------------------------------
alter table public.purchase_returns add column if not exists discount numeric(14,3) not null default 0 check (discount >= 0);

create or replace function public.po_returns_value(p_order bigint)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum((select coalesce(sum(l.quantity * l.unit_price), 0) from purchase_return_lines l where l.return_id = r.id) - r.discount), 0)
    from purchase_returns r where r.order_id = p_order
$$;
revoke execute on function public.po_returns_value(bigint) from public, anon, authenticated;

-- حصة المرتجع من خصم الأمر: بنسبة ما أُرجع، وآخر مرتجع يأخذ الباقي بالضبط
create or replace function public.po_return_discount(p_return bigint)
returns numeric language sql stable security definer set search_path = public as $$
  with r as (select id, order_id from purchase_returns where id = p_return),
  g as (select coalesce(sum(l.quantity * l.unit_price), 0) as v from purchase_order_lines l join r on l.order_id = r.order_id),
  a as (select coalesce(sum(l.quantity * l.unit_price), 0) as total, coalesce(sum(l.quantity * l.unit_price) filter (where x.id = r.id), 0) as this
          from r join purchase_returns x on x.order_id = r.order_id join purchase_return_lines l on l.return_id = x.id),
  p as (select coalesce(sum(x.discount), 0) as v from r join purchase_returns x on x.order_id = r.order_id and x.id <> r.id)
  select case when g.v > 0 then least(round(a.this, 3), greatest(0, round(o.discount * least(a.total / g.v, 1), 3) - p.v)) else 0 end
    from r join purchase_orders o on o.id = r.order_id, g, a, p
$$;
revoke execute on function public.po_return_discount(bigint) from public, anon, authenticated;

-- تكلفة وحدة البند بعد خصم الأمر (فارغة إذا كان بلا سعر)
create or replace function public.po_line_cost(p_line bigint)
returns numeric language sql stable security definer set search_path = public as $$
  select case when l.unit_price > 0 then round(l.unit_price * (g.v - o.discount) / g.v, 6) end
    from purchase_order_lines l join purchase_orders o on o.id = l.order_id,
         lateral (select sum(x.quantity * x.unit_price) as v from purchase_order_lines x where x.order_id = o.id) g
   where l.id = p_line
$$;
revoke execute on function public.po_line_cost(bigint) from public, anon, authenticated;

select pg_temp.swap('public.create_purchase_return(bigint,date,text,jsonb)',
  $a$  if n = 0 then raise exception 'NO_LINES'; end if;
$a$,
  $a$  if n = 0 then raise exception 'NO_LINES'; end if;
  update purchase_returns set discount = po_return_discount(r_id) where id = r_id;
$a$);
select pg_temp.swap('public.create_purchase_return(bigint,date,text,jsonb)',
  $a$select round(coalesce(sum(quantity * unit_price), 0), 3) into done from$a$,
  $a$select round(coalesce(sum(quantity * unit_price), 0), 3) - (select discount from purchase_returns where id = r_id) into done from$a$);
select pg_temp.swap('public.create_purchase_return(bigint,date,text,jsonb)',
  $a$po.warehouse_id, -qty, l.unit_price, 'po_return'$a$, $a$po.warehouse_id, -qty, po_line_cost(l.id), 'po_return'$a$);

-- التقارير
select pg_temp.swap('public.plot_spending_report(date,date)',
  'select x.warehouse_id as wid, sum(l.quantity * l.unit_price) as v
      from purchase_returns x join purchase_return_lines l on l.return_id = x.id',
  'select x.warehouse_id as wid, sum((select coalesce(sum(l.quantity * l.unit_price), 0) from purchase_return_lines l where l.return_id = x.id) - x.discount) as v
      from purchase_returns x');
select pg_temp.swap('public.report_direct_deliveries(date,date,bigint[])',
  'l.item_id, 0, 0, l.quantity, l.quantity * l.unit_price
',
  'l.item_id, 0, 0, l.quantity, l.quantity * l.unit_price
           * coalesce(1 - x.discount / nullif((select sum(y.quantity * y.unit_price) from purchase_return_lines y where y.return_id = x.id), 0), 1)
');
select pg_temp.swap('public.backup_sheets()',
  '(select round(coalesce(sum(l.quantity * l.unit_price), 0), 3) from purchase_return_lines l where l.return_id = x.id)',
  '(select round(coalesce(sum(l.quantity * l.unit_price), 0), 3) - x.discount from purchase_return_lines l where l.return_id = x.id)');
do $$ begin
  if to_regprocedure('public.export_expenses_for_costing(text)') is not null then
    perform pg_temp.swap('public.export_expenses_for_costing(text)',
      'round(coalesce(ret.value, 0) + coalesce(o.discount, 0), 3)', 'round(po_returns_value(o.id) + coalesce(o.discount, 0), 3)');
  end if;
end $$;

-- ---------------------------------------------------------------------
--  مصروف القسيمة والميزانية بعد المرتجع
-- ---------------------------------------------------------------------
create or replace function public.building_spent(p_wh bigint)
returns numeric language sql stable security definer set search_path = public as $$
  select coalesce(sum(coalesce((select sum(l.quantity * l.unit_price) from purchase_order_lines l where l.order_id = o.id), 0) - o.discount - po_returns_value(o.id)), 0)
    from purchase_orders o
   where o.warehouse_id = p_wh and o.status not in ('draft', 'cancelled')
$$;
select pg_temp.swap('public.plot_spending()', '- coalesce(o.discount, 0))', '- coalesce(o.discount, 0) - po_returns_value(o.id))');

drop trigger if exists trg_budget_ret on public.purchase_returns;
create constraint trigger trg_budget_ret after insert or delete or update of discount on public.purchase_returns
  deferrable initially deferred for each row execute function public.budget_po_check();

-- ---------------------------------------------------------------------
--  المبلغ المدفوع فعلاً
--  فارغ: الأمر غير مدفوع، أو مدفوع من رصيد المورد (المبلغ في supplier_ledger)
-- ---------------------------------------------------------------------
alter table public.purchase_orders add column if not exists paid_amount numeric(14,3) check (paid_amount >= 0);

create or replace function public.po_paid_amount_guard()
returns trigger language plpgsql set search_path = public as $$
begin
  if current_user = 'authenticated' then new.paid_amount := case when tg_op = 'UPDATE' then old.paid_amount end; end if;
  if not coalesce(new.paid, false) or new.payment_method = 'balance' then new.paid_amount := null; end if;
  return new;
end $$;
drop trigger if exists trg_zz_po_paid_amount on public.purchase_orders;
create trigger trg_zz_po_paid_amount before insert or update on public.purchase_orders
  for each row execute function public.po_paid_amount_guard();

-- عند الدفع يُحفظ المستحق كاملاً (بعد الخصم والمرتجع). مؤجّل لنهاية العملية حتى تكتمل البنود والخصم
create or replace function public.po_paid_amount_fill()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  update purchase_orders o set paid_amount = greatest(0, round(g.v - o.discount - po_returns_value(o.id), 3))
    from (select sum(quantity * unit_price) as v from purchase_order_lines where order_id = new.id) g
   where o.id = new.id and o.paid and o.payment_method is distinct from 'balance' and o.paid_amount is null and g.v is not null;
  return null;
end $$;
revoke execute on function public.po_paid_amount_fill() from public, anon, authenticated;
drop trigger if exists trg_po_paid_fill on public.purchase_orders;
create constraint trigger trg_po_paid_fill after insert or update of paid, payment_method on public.purchase_orders
  deferrable initially deferred for each row execute function public.po_paid_amount_fill();

-- تصحيح المبلغ المدفوع (دفعت الفرق بعد تعديل الأمر، أو أعاد المورد لك مبلغاً)
create or replace function public.set_paid_amount(p_id bigint, p_amount numeric)
returns void language plpgsql security definer set search_path = public as $$
declare po record; net numeric; a numeric := round(p_amount, 3);
begin
  if not doc_perm('po', p_id, 'pay') then raise exception 'NOT_ALLOWED'; end if;
  select * into po from purchase_orders where id = p_id for update;
  if not found or not po.paid or po.payment_method is not distinct from 'balance' then raise exception 'NOT_ALLOWED'; end if;
  if a is not distinct from po.paid_amount then return; end if;
  select round(coalesce(sum(quantity * unit_price), 0) - po.discount, 3) into net from purchase_order_lines where order_id = p_id;
  if a is null or a < 0 or a > greatest(net, coalesce(po.paid_amount, 0)) then raise exception 'PAID_AMOUNT_INVALID'; end if;
  update purchase_orders set paid_amount = a where id = p_id;
end $$;
revoke execute on function public.set_paid_amount(bigint, numeric) from public, anon;
grant execute on function public.set_paid_amount(bigint, numeric) to authenticated;

-- الأوامر المدفوعة سابقاً: قيمتها الحالية، كما كان الموقع يحسبها
update public.purchase_orders o set paid_amount = greatest(0, round(g.v - o.discount - po_returns_value(o.id), 3))
  from (select order_id, sum(quantity * unit_price) as v from public.purchase_order_lines group by order_id) g
 where g.order_id = o.id and o.paid and o.payment_method is distinct from 'balance' and o.paid_amount is null;

-- ---------------------------------------------------------------------
--  متوسط تكلفة الصنف
-- ---------------------------------------------------------------------
drop trigger if exists trg_a_movement_cost_edit on public.stock_movements;
drop trigger if exists trg_movement_replay on public.stock_movements;
alter table public.item_cost_store alter column unit_cost type numeric(16,6);
alter table public.stock_movements alter column unit_cost type numeric(16,6);
alter table public.stock_movements add column if not exists cost_auto boolean not null default false;   -- التكلفة وضعها النظام من المتوسط
alter table public.stock_movements add column if not exists ref_line_id bigint;                          -- بند أمر الشراء المستلم

-- حركات قديمة بلا تكلفة: تُثبَّت على التكلفة الحالية
update public.stock_movements m set unit_cost = c.unit_cost, cost_auto = true
  from public.item_cost_store c where c.item_id = m.item_id and m.unit_cost is null and c.unit_cost > 0;

-- متوسط جديد بعد حركة: الوارد بتكلفته، ومرتجع المورد يخرج بتكلفة شرائه، وغيرهما لا يغيّر المتوسط
create or replace function public.next_avg_cost(p_avg numeric, p_stock numeric, p_type text, p_qty numeric, p_cost numeric)
returns numeric language sql immutable set search_path = public as $$
  select case
    when coalesce(p_cost, 0) <= 0 or not (p_qty > 0 or p_type = 'return_out') then p_avg
    when p_qty > 0 and (p_stock <= 0 or coalesce(p_avg, 0) = 0) then p_cost
    when p_stock + p_qty > 0 and p_stock * p_avg + p_qty * p_cost > 0 then round((p_stock * p_avg + p_qty * p_cost) / (p_stock + p_qty), 6)
    else p_avg end
$$;
revoke execute on function public.next_avg_cost(numeric, numeric, text, numeric, numeric) from public, anon, authenticated;

-- قبل تعديل الرصيد (الاسم trg_a_ يسبق trg_apply_stock_movement)
create or replace function public.movement_cost()
returns trigger language plpgsql security definer set search_path = public as $$
declare cur numeric; total numeric; q numeric; nxt numeric;
begin
  insert into item_cost_store (item_id, unit_cost) values (new.item_id, 0) on conflict (item_id) do nothing;
  select unit_cost into cur from item_cost_store where item_id = new.item_id for update;
  q := case when new.movement_type::text in ('issue', 'transfer_out', 'return_out') then -abs(new.quantity) else new.quantity end;
  new.cost_auto := coalesce(new.unit_cost, 0) = 0;
  if new.cost_auto then new.unit_cost := nullif(cur, 0); return new; end if;
  select coalesce(sum(quantity), 0) into total from stock where item_id = new.item_id;
  nxt := next_avg_cost(cur, total, new.movement_type::text, q, new.unit_cost);
  if nxt is distinct from cur then update item_cost_store set unit_cost = nxt where item_id = new.item_id; end if;
  return new;
end $$;
revoke execute on function public.movement_cost() from public, anon, authenticated;
drop trigger if exists trg_a_movement_cost on public.stock_movements;
create trigger trg_a_movement_cost before insert on public.stock_movements
  for each row execute function public.movement_cost();

-- تعديل تكلفة حركة من الشاشة (تعرض ٣ خانات): نفس الرقم لا يغيّر شيئاً
create or replace function public.movement_cost_edit()
returns trigger language plpgsql set search_path = public as $$
begin
  if current_setting('app.cost_sync', true) = 'on' then return new; end if;
  if round(new.unit_cost, 3) is not distinct from round(old.unit_cost, 3) then new.unit_cost := old.unit_cost;
  else new.cost_auto := coalesce(new.unit_cost, 0) = 0; end if;
  return new;
end $$;
drop trigger if exists trg_a_movement_cost_edit on public.stock_movements;
create trigger trg_a_movement_cost_edit before update of unit_cost on public.stock_movements
  for each row execute function public.movement_cost_edit();

-- إعادة حساب متوسط الصنف من أول حركة، بعد تصحيح أو حذف حركة. تكلفة كتبها المدير بيده في صفحة الأصناف بعد أول حركة لا تدخل فيه
create or replace function public.item_cost_replay(p_item bigint)
returns void language plpgsql security definer set search_path = public as $$
declare m record; cur numeric; total numeric := 0; n int := 0;
begin
  perform 1 from item_cost_store where item_id = p_item for update;
  if not found then return; end if;
  perform set_config('app.cost_sync', 'on', true);
  for m in select id, movement_type::text as k, quantity, unit_cost, cost_auto from stock_movements where item_id = p_item order by created_at, id loop
    n := n + 1;
    if n = 1 and m.cost_auto then cur := m.unit_cost; end if;
    if m.cost_auto or coalesce(m.unit_cost, 0) = 0 then
      if cur is not null and (cur is distinct from m.unit_cost or not m.cost_auto) then
        update stock_movements set unit_cost = cur, cost_auto = true where id = m.id;
      end if;
    else
      cur := next_avg_cost(cur, total, m.k, m.quantity, m.unit_cost);
    end if;
    total := total + m.quantity;
  end loop;
  perform set_config('app.cost_sync', 'off', true);
  if cur > 0 then update item_cost_store set unit_cost = cur where item_id = p_item and unit_cost is distinct from cur; end if;
end $$;
revoke execute on function public.item_cost_replay(bigint) from public, anon, authenticated;

create or replace function public.movement_cost_replay()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'UPDATE' and new.quantity = old.quantity and new.created_at = old.created_at
     and (new.unit_cost is not distinct from old.unit_cost or new.cost_auto) then return null; end if;
  perform item_cost_replay(old.item_id);
  return null;
end $$;
revoke execute on function public.movement_cost_replay() from public, anon, authenticated;
drop trigger if exists trg_movement_replay on public.stock_movements;
create constraint trigger trg_movement_replay after delete or update of quantity, unit_cost, created_at on public.stock_movements
  deferrable initially deferred for each row execute function public.movement_cost_replay();

-- تصحيح سعر أو كمية أو خصم أمر مستلم: تتبعه تكلفة ما استُلم منه
create or replace function public.po_cost_sync()
returns trigger language plpgsql security definer set search_path = public as $$
declare oid_ bigint;
begin
  if tg_table_name = 'purchase_orders' then oid_ := new.id;
  else oid_ := case when tg_op = 'DELETE' then old.order_id else new.order_id end; end if;
  if not exists (select 1 from stock_movements where ref_type = 'po' and ref_id = oid_) then return null; end if;
  perform set_config('app.cost_sync', 'on', true);
  update stock_movements m set unit_cost = po_line_cost(l.id), cost_auto = false
    from purchase_order_lines l
   where m.ref_type = 'po' and m.ref_id = oid_ and m.movement_type::text = 'receipt' and l.order_id = oid_ and l.item_id = m.item_id
     and (l.id = m.ref_line_id or (m.ref_line_id is null and not exists (
           select 1 from purchase_order_lines x where x.order_id = oid_ and x.item_id = l.item_id and x.id <> l.id)))
     and po_line_cost(l.id) is not null and m.unit_cost is distinct from po_line_cost(l.id);
  perform set_config('app.cost_sync', 'off', true);
  return null;
end $$;
revoke execute on function public.po_cost_sync() from public, anon, authenticated;
drop trigger if exists trg_cost_pol on public.purchase_order_lines;
create constraint trigger trg_cost_pol after insert or delete or update of quantity, unit_price on public.purchase_order_lines
  deferrable initially deferred for each row execute function public.po_cost_sync();
drop trigger if exists trg_cost_po on public.purchase_orders;
create constraint trigger trg_cost_po after update of discount on public.purchase_orders
  deferrable initially deferred for each row execute function public.po_cost_sync();

-- الاستلام: التكلفة بعد الخصم، والمتوسط تحسبه الحركة. ما يُسلَّم مباشرة بلا تخزين لا يغيّر متوسط المخزون الموجود
select pg_temp.swap('public.receive_po_line(bigint,numeric,text)',
  $a$quantity, unit_cost, ref_type, ref_id, note)
    values ('receipt', l.item_id, po.warehouse_id, p_qty, l.unit_price, 'po', po.id, coalesce(p_note, po.number));$a$,
  $a$quantity, unit_cost, ref_type, ref_id, note, ref_line_id)
    values ('receipt', l.item_id, po.warehouse_id, p_qty, po_line_cost(l.id), 'po', po.id, coalesce(p_note, po.number), l.id);$a$);
select pg_temp.swap('public.receive_po_line(bigint,numeric,text)',
  'update items set unit_cost = l.unit_price where id = l.item_id and l.unit_price > 0;',
  'update items set unit_cost = po_line_cost(l.id) where id = l.item_id and l.unit_price > 0 and po.direct_unit
     and not exists (select 1 from stock s where s.item_id = l.item_id and s.quantity > 0);');

-- نفس الرقم المعروض (٣ خانات) من صفحة الأصناف لا يغيّر المتوسط
create or replace function public.item_cost_move()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.unit_cost is not null then
    insert into item_cost_store as s (item_id, unit_cost) values (new.id, new.unit_cost)
    on conflict (item_id) do update set unit_cost = excluded.unit_cost where round(s.unit_cost, 3) is distinct from round(excluded.unit_cost, 3);
    new.unit_cost := null;
  end if;
  return new;
end $$;

notify pgrst, 'reload schema';
