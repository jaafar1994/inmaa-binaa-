-- =====================================================================
--  تكلفة الصنف في جدول محمي، مع السماح بطلب العمود القديم
--  برنامج GRG يطلب items(unit_cost) مباشرة، وكان الطلب يُرفض كله بعد إخفاء التكلفة فتعطل تقريران فيه.
--  1) تنتقل التكلفة إلى جدول item_cost_store الذي لا يقرؤه أي حساب مباشرة، والموقع يقرؤها عن طريق item_costs كما هو.
--  2) يبقى العمود items.unit_cost موجوداً وفارغاً دائماً، فتنجح قراءته ولا تظهر منه أي تكلفة لأحد.
--  3) أي كتابة على العمود (تعديل صنف، استيراد، استلام أمر شراء) تُحفظ تلقائياً في الجدول المحمي.
--  لا تضيع أي تكلفة: يُتحقق من نقل كل القيم قبل تفريغ العمود. يمكن تشغيله أكثر من مرة.
--  يُشغَّل بعد hide_costs_suppliers.sql
-- =====================================================================
create table if not exists public.item_cost_store (
  item_id   bigint primary key references public.items(id) on delete cascade deferrable initially deferred,
  unit_cost numeric(14,3) not null default 0
);
alter table public.item_cost_store enable row level security;
revoke all on public.item_cost_store from anon, authenticated;

alter table public.items alter column unit_cost drop not null, alter column unit_cost drop default;
alter table public.items disable trigger user;
insert into public.item_cost_store (item_id, unit_cost)
select id, unit_cost from public.items where unit_cost is not null
on conflict (item_id) do update set unit_cost = excluded.unit_cost;
do $$
begin
  if exists (select 1 from public.items i left join public.item_cost_store c on c.item_id = i.id
              where i.unit_cost is not null and c.unit_cost is distinct from i.unit_cost) then
    raise exception 'COST_COPY_MISMATCH';
  end if;
end $$;
set constraints all immediate;
update public.items set unit_cost = null where unit_cost is not null;
alter table public.items enable trigger user;

create or replace function public.item_cost_move()
returns trigger language plpgsql security definer set search_path = public as $$
begin
  if new.unit_cost is not null then
    insert into item_cost_store as s (item_id, unit_cost) values (new.id, new.unit_cost)
    on conflict (item_id) do update set unit_cost = excluded.unit_cost where s.unit_cost is distinct from excluded.unit_cost;
    new.unit_cost := null;
  end if;
  return new;
end $$;
revoke execute on function public.item_cost_move() from public, anon, authenticated;
drop trigger if exists trg_item_cost_move on public.items;
create trigger trg_item_cost_move before insert or update of unit_cost on public.items
  for each row execute function public.item_cost_move();

-- سجل تعديلات التكلفة يبقى كما كان
drop trigger if exists trg_audit on public.item_cost_store;
create trigger trg_audit after update on public.item_cost_store
  for each row execute function public.audit_row();

create or replace function public.item_costs()
returns table (item_id bigint, unit_cost numeric) language sql stable security definer set search_path = public as $$
  select i.id, coalesce(c.unit_cost, 0) from items i left join item_cost_store c on c.item_id = i.id
   where my_role() is not null and not mprice_hidden()
$$;

create or replace function pg_temp.swap(p_fn regprocedure, p_old text, p_new text) returns void language plpgsql as $$
declare d text := pg_get_functiondef(p_fn);
begin
  if position(p_new in d) > 0 then return; end if;
  if position(p_old in d) = 0 then raise exception 'NOT_FOUND in %: %', p_fn, p_old; end if;
  execute replace(d, p_old, p_new);
end $$;

select pg_temp.swap('public.backup_sheets()', 'i.reorder_level, i.unit_cost,',
  'i.reorder_level, (select c.unit_cost from item_cost_store c where c.item_id = i.id),');
select pg_temp.swap('public.backup_sheets()', 's.quantity, i.unit_cost, round(s.quantity * coalesce(i.unit_cost, 0), 3)',
  's.quantity, (select c.unit_cost from item_cost_store c where c.item_id = i.id), round(s.quantity * coalesce((select c.unit_cost from item_cost_store c where c.item_id = i.id), 0), 3)');

grant select on public.items to authenticated;

notify pgrst, 'reload schema';
